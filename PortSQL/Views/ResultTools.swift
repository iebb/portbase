import SwiftUI

extension QueryResultTable {
    func masking(_ names: Set<String>) -> Self {
        let indices = columns.indices.filter { names.contains(columns[$0].name) }
        guard !indices.isEmpty else { return self }
        var copy = self
        copy.documents = nil
        copy.profiles = []
        copy.rows = rows.map { row in
            var cells = row.cells
            for index in indices where cells.indices.contains(index) { cells[index] = .text("••••") }
            return QueryRow(cells: cells)
        }
        return copy
    }
}

struct ResultDifference: Identifiable {
    let id: QueryCell
    let before: QueryRow?
    let after: QueryRow?

    static func changes(_ old: QueryResultTable, _ new: QueryResultTable, key: Int?) -> [Self]? {
        guard old.columns.map(\.name) == new.columns.map(\.name) else { return nil }
        func index(_ table: QueryResultTable) -> ([QueryCell], [QueryCell: QueryRow])? {
            var order: [QueryCell] = []
            var rows: [QueryCell: QueryRow] = [:]
            for (position, row) in table.rows.enumerated() {
                guard row.cells.count == table.columns.count else { return nil }
                let identifier: QueryCell
                if let key {
                    guard row.cells.indices.contains(key), !row.cells[key].isNull else { return nil }
                    identifier = row.cells[key]
                } else {
                    identifier = .integer(String(position + 1))
                }
                guard rows.updateValue(row, forKey: identifier) == nil else { return nil }
                order.append(identifier)
            }
            return (order, rows)
        }
        guard let (original, before) = index(old), let (updated, after) = index(new) else { return nil }
        return (original + updated.filter { before[$0] == nil }).compactMap { identifier in
            let left = before[identifier], right = after[identifier]
            guard left?.cells != right?.cells else { return nil }
            return Self(id: identifier, before: left, after: right)
        }
    }
}

@MainActor
private final class ResultSnapshot: ObservableObject {
    static let shared = ResultSnapshot()
    @Published var table: QueryResultTable?
    var title = ""
}

struct ResultTools: View {
    @EnvironmentObject private var workspace: WorkspaceViewModel
    @ObservedObject private var snapshot = ResultSnapshot.shared
    @State private var comparing = false

    var body: some View {
        Menu {
            Menu("Mask Columns", systemImage: "eye.slash") {
                if !workspace.maskedNames.isEmpty {
                    Button("Show All Columns") { workspace.clearMasks() }
                }
                ForEach(workspace.result.columns) { column in
                    Toggle(column.name, isOn: Binding(get: {
                        workspace.maskedNames.contains(column.name)
                    }, set: { enabled in
                        workspace.maskColumn(column.name, enabled: enabled)
                        if enabled { snapshot.table = snapshot.table?.masking([column.name]) }
                    }))
                }
            }
            .disabled(workspace.hasPendingChanges || workspace.isRunning || workspace.isSubmittingPendingEdits)
            Button("Keep for Comparison", systemImage: "pin") {
                snapshot.title = [workspace.selectedBookmark?.name, workspace.result.sourceTableReference]
                    .compactMap { $0 }.joined(separator: " · ")
                snapshot.table = workspace.result
            }
            if snapshot.table != nil {
                Button("Compare Results", systemImage: "arrow.left.arrow.right") { comparing = true }
                Button("Clear Comparison", systemImage: "xmark") { snapshot.table = nil }
            }
        } label: {
            Label("Result Tools", systemImage: workspace.maskedNames.isEmpty ? "ellipsis.circle" : "eye.slash")
                .labelStyle(.iconOnly).frame(minWidth: Sizes.control, minHeight: Sizes.control)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .sheet(isPresented: $comparing) {
            if let table = snapshot.table {
                ComparisonView(title: snapshot.title, before: table.masking(workspace.maskedNames), after: workspace.result)
            }
        }
    }
}

private struct ComparisonView: View {
    let title: String
    let before: QueryResultTable
    let after: QueryResultTable
    @State private var key = -1

    var body: some View {
        PortbaseSheet(L10n.text("Compare Results"), subtitle: title) {
            VStack {
                Picker("Match Rows", selection: $key) {
                    Text("Row Order").tag(-1)
                    ForEach(after.columns.indices, id: \.self) { index in
                        Text(verbatim: after.columns[index].name).tag(index)
                    }
                }
                if before.isTruncated == true || after.isTruncated == true {
                    Text("Loaded rows only").foregroundStyle(.orange)
                }
                if let differences = ResultDifference.changes(before, after, key: key < 0 ? nil : key) {
                    if differences.isEmpty { Text("No differences") }
                    List(differences) { difference in
                        VStack(alignment: .leading) {
                            Text(verbatim: difference.id.cellText).font(.headline)
                            ForEach(after.columns.indices, id: \.self) { index in
                                let left = difference.before?.cells[index]
                                let right = difference.after?.cells[index]
                                if left != right {
                                    Text(verbatim: after.columns[index].name).foregroundStyle(.secondary)
                                    Text(verbatim: "\(value(left)) → \(value(right))").textSelection(.enabled)
                                }
                            }
                        }
                    }
                } else {
                    Text("Use matching columns and a unique, non-null key.")
                }
            }.padding()
        }
        .portbaseDesktopSheetSize(width: 640, height: 460)
    }

    private func value(_ cell: QueryCell?) -> String {
        guard let cell else { return "—" }
        if case .text(let text) = cell { return String(reflecting: text) }
        return cell.isNull ? "NULL" : cell.exactValue
    }
}
