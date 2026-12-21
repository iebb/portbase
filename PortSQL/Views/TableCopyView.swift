import SwiftUI

struct TableCopy: Sendable {
    let source: ConnectionProfile
    let destination: ConnectionProfile
    let schema: String
    let name: String
    let rows: QueryResultTable
    let types: [String]

    static func allowed(_ type: String) -> Bool {
        let pattern = #"^(?:tinyint|smallint|mediumint|int|integer|bigint|numeric|decimal|real|double(?: precision)?|float|bool(?:ean)?|char(?:acter)?(?: varying)?|varchar|(?:tiny|medium|long)?text|date|datetime|time(?:stamp)?|year|uuid|jsonb?)(?:\([0-9]+(?:, ?[0-9]+)?\))?(?: unsigned| with time zone| without time zone)?$"#
        return DatabaseService.isSafeSchemaType(type) && type.lowercased().range(of: pattern, options: .regularExpression) != nil
    }

    var names: [String] { rows.columns.map(\.name) }

    func ddl() throws -> String {
        let engine = destination.engine
        guard source.engine == engine, engine.supportsConsoleTransactions, !destination.isReadOnly,
              source.id != destination.id, !name.isEmpty, !name.contains("\0"), !schema.isEmpty, !schema.contains("\0"),
              !names.isEmpty, names.count == types.count, Set(names).count == names.count,
              names.allSatisfy({ !$0.contains("\0") }), types.allSatisfy(Self.allowed),
              rows.isTruncated != true, rows.rows.count <= 10_000 else { throw DataTransferError.invalidMapping }
        let table = DataTransferCodec.qualifiedTable(schema: schema, table: name, engine: engine)
        let columns = zip(names, types).map { DataTransferCodec.identifier($0, engine: engine) + " " + $1 }
        return "CREATE TABLE \(table) (\(columns.joined(separator: ", ")))" + (engine.isMySQLFamily ? " ENGINE=InnoDB" : "")
    }

    func insert(_ count: Int) -> String {
        DataImportPlan.insertSQL(engine: destination.engine, schemaName: schema, tableName: name, names: names, rows: count)
    }
}

extension DatabaseService {
    func previewCopy(from source: ConnectionProfile, table: SchemaTableDescriptor,
                     to destination: ConnectionProfile, name: String) async throws -> TableCopy {
        let engine = source.engine
        guard engine.supportsConsoleTransactions, engine == destination.engine, !destination.isReadOnly,
              source.id != destination.id, !name.isEmpty else { throw DataTransferError.invalidMapping }
        let schema = engine.isMySQLFamily ? source.trimmedDefaultDatabase : table.schemaName
        let target = engine.isMySQLFamily ? destination.trimmedDefaultDatabase : "public"
        guard !schema.isEmpty, !target.isEmpty else { throw DataTransferError.invalidMapping }
        let metadata = engine.isMySQLFamily
            ? "SELECT COLUMN_NAME, COLUMN_TYPE FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ? ORDER BY ORDINAL_POSITION"
            : """
              SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod)
              FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON a.attrelid = c.oid
              JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
              WHERE n.nspname = $1 AND c.relname = $2 AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
              """
        let columns = try await execute(query: metadata, values: [.string(schema), .string(table.name)], profile: source, policy: .readOnly)
        guard !columns.rows.isEmpty, columns.rows.allSatisfy({ $0.cells.count == 2 && TableCopy.allowed($0.cells[1].displayValue) })
            else { throw DatabaseServiceError.unsupported }
        let reference = DataTransferCodec.qualifiedTable(schema: schema, table: table.name, engine: engine)
        let rows = try await execute(query: "SELECT * FROM " + reference + " LIMIT 10001", profile: source, policy: .readOnly)
        guard rows.isTruncated != true, rows.rows.count <= 10_000 else { throw CopyError.tooMany }
        guard rows.columns.map(\.name) == columns.rows.map({ $0.cells[0].displayValue }) else { throw DataTransferError.invalidMapping }
        let copy = TableCopy(source: source, destination: destination, schema: target, name: name, rows: rows,
                             types: columns.rows.map { $0.cells[1].displayValue })
        _ = try copy.ddl()
        return copy
    }

    func copyTable(_ copy: TableCopy, policy: DatabaseExecutionPolicy) async throws {
        guard case .mutation(nil) = policy else { throw DatabaseServiceError.unsafeQueryRequiresConfirmation }
        let ddl = try copy.ddl()
        let target = copy.destination
        let session = UUID()
        let transactionalDDL = target.engine == .postgresql
        let names = copy.names
        let types = copy.types.map(DataTransferCodec.sqlValueType(for:))
        var committing = false
        do {
            try Task.checkCancellation()
            _ = try await execute(query: ddl, profile: target, policy: policy,
                                  sessionID: transactionalDDL ? session : nil, manualCommit: transactionalDDL)
            let batch = Self.importBatchRows(columns: names.count)
            for start in stride(from: 0, to: copy.rows.rows.count, by: batch) {
                try Task.checkCancellation()
                let end = min(start + batch, copy.rows.rows.count)
                var values: [QueryBoundValue] = []
                for index in start..<end {
                    let cells = copy.rows.rows[index].cells
                    guard cells.count == names.count else { throw DataTransferError.invalidMapping }
                    for column in names.indices {
                        values.append(try DataTransferCodec.boundValue(cells[column], type: types[column], column: names[column], row: index + 1))
                    }
                }
                let result = try await execute(query: copy.insert(end - start), values: values, profile: target,
                                               policy: policy, sessionID: session, manualCommit: true)
                guard result.affectedRowCount == end - start else {
                    throw DatabaseServiceError.unexpectedAffectedRowCount(expected: end - start, actual: result.affectedRowCount ?? -1)
                }
            }
            try Task.checkCancellation()
            if transactionalDDL || !copy.rows.rows.isEmpty {
                committing = true
                try await finishConsoleTransaction(session, commit: true)
            }
            await closeConsole(session)
        } catch {
            try? await finishConsoleTransaction(session, commit: false)
            await closeConsole(session)
            if committing { throw DataTransferError.commitUncertain }
            throw error
        }
    }
}

private enum CopyError: LocalizedError {
    case tooMany
    var errorDescription: String? { L10n.text("Copy supports up to 10,000 rows.") }
}

struct TableCopyView: View {
    @EnvironmentObject private var bookmarks: BookmarkStore
    @State private var sourceID: UUID?
    @State private var targetID: UUID?
    @State private var tableID: UUID?
    @State private var tables: [SchemaTableDescriptor] = []
    @State private var name = ""
    @State private var preview: TableCopy?
    @State private var failure: String?
    @State private var task: Task<Void, Never>?
    @State private var completed = false
    @State private var confirming = false

    var body: some View {
        PortbaseSheet(L10n.text("Copy Table")) {
            Form {
                if let preview {
                    Section {
                        Text(verbatim: preview.source.name + " → " + preview.destination.name)
                        Text(L10n.plural("row_count", count: preview.rows.rows.count))
                        Text(verbatim: (try? preview.ddl()) ?? "").font(.codeCaption).textSelection(.enabled)
                        if !preview.rows.rows.isEmpty { Text(verbatim: preview.insert(1)).font(.codeCaption) }
                        Text("Copies columns and rows only. Keys, defaults and indexes are omitted.")
                        if preview.destination.engine.isMySQLFamily {
                            Text("A failed copy may leave an empty table.").foregroundStyle(.orange)
                        }
                    }
                    if !completed {
                        Button("Copy Table") { confirming = true }.disabled(task != nil)
                        Button("Back") { self.preview = nil }.disabled(task != nil)
                    } else { Label("Done", systemImage: "checkmark") }
                } else {
                    selectors.disabled(task != nil)
                }
                if let failure { Text(failure).foregroundStyle(.red) }
                if task != nil { ProgressView() }
            }
            .portbaseForm()
        }
        .portbaseDesktopSheetSize(width: 660, height: 510)
        .onDisappear { task?.cancel() }
        .confirmationDialog("Copy Table", isPresented: $confirming, titleVisibility: .visible) {
            Button("Copy Table") {
                guard let preview else { return }
                run {
                    guard bookmarks.bookmark(with: preview.destination.id) == preview.destination,
                          bookmarks.bookmark(with: preview.source.id) == preview.source else { throw DataTransferError.invalidMapping }
                    try await DatabaseService.shared.copyTable(preview, policy: .mutation())
                    completed = true
                }
            }
        }
    }

    @ViewBuilder private var selectors: some View {
        let source = sourceID.flatMap { bookmarks.bookmark(with: $0) }
        let target = targetID.flatMap { bookmarks.bookmark(with: $0) }
        Picker("Source", selection: $sourceID) {
            Text("—").tag(nil as UUID?)
            ForEach(bookmarks.bookmarks.filter { $0.engine.supportsConsoleTransactions }) { Text($0.name).tag(Optional($0.id)) }
        }
        .onChange(of: sourceID) {
            tables = []
            tableID = nil
            targetID = nil
            guard let source else { return }
            run { tables = try await DatabaseService.shared.loadSchema(profile: source).filter { $0.objectKind == nil || $0.objectKind == .table } }
        }
        Picker("Table", selection: $tableID) {
            Text("—").tag(nil as UUID?)
            ForEach(tables) { Text($0.displayName).tag(Optional($0.id)) }
        }.onChange(of: tableID) { name = tables.first { $0.id == tableID }?.name ?? "" }
        Picker("Destination", selection: $targetID) {
            Text("—").tag(nil as UUID?)
            ForEach(bookmarks.bookmarks.filter { !$0.isReadOnly && $0.engine == source?.engine && $0.id != sourceID }) {
                Text($0.name).tag(Optional($0.id))
            }
        }
        TextField("Table", text: $name)
        Button("Preview") {
            guard let source, let target, let table = tables.first(where: { $0.id == tableID }) else { return }
            run { preview = try await DatabaseService.shared.previewCopy(from: source, table: table, to: target, name: name) }
        }.disabled(target == nil || tableID == nil || name.isEmpty)
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        failure = nil
        task = Task {
            defer { task = nil }
            do { try await operation() }
            catch { failure = DatabaseErrorFormatter.message(for: error) }
        }
    }
}
