import AppIntents
import CryptoKit
import SwiftUI

@MainActor
enum WorkspaceStores {
    static let bookmarks = BookmarkStore(cloudSyncEnabled: !WorkspaceFileStore.isTestHost)
    static let library = WorkspaceLibraryStore(directory: WorkspaceFileStore.directory, cloudSyncEnabled: !WorkspaceFileStore.isTestHost)
}

struct ApprovedQuery: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Saved Query"
    static let defaultQuery = ApprovedQueryLookup()
    let id: String
    let title: String
    let server: String
    var displayRepresentation: DisplayRepresentation { .init(title: "\(title)", subtitle: "\(server)") }

    static func fingerprint(_ snippet: SavedQuerySnippet, profile: ConnectionProfile, bastion: SSHBastion? = nil) -> String? {
        let engine = profile.engine
        guard snippet.bookmarkID == profile.id, snippet.engine == nil || snippet.engine == engine,
              engine.isSQL, profile.isReadOnly, !profile.usesSSHTunnel || profile.sshBastionID == bastion?.id,
              SQLSafetyService.isReadOnlySQL(snippet.sql, engine: engine),
              SQLEditingService.statementRanges(in: snippet.sql, engine: engine).count == 1,
              QueryParameterService.parameters(in: snippet.sql, engine: engine).isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .iso8601
        guard let query = try? encoder.encode(snippet), let connection = try? encoder.encode(profile),
              let hop = try? encoder.encode(bastion) else { return nil }
        return SHA256.hash(data: query + connection + hop).hexEncoded()
    }

    @MainActor static func resolve(_ snippet: SavedQuerySnippet) -> (ApprovedQuery, ConnectionProfile)? {
        guard let id = snippet.bookmarkID, let profile = WorkspaceStores.bookmarks.bookmark(with: id) else { return nil }
        let bastion = profile.sshBastionID.flatMap { SSHBastionStore.shared.bastion(with: $0) }
        guard let digest = fingerprint(snippet, profile: profile, bastion: bastion) else { return nil }
        return (ApprovedQuery(id: digest, title: snippet.title, server: profile.name), profile)
    }

    static let preference = "Portbase.approvedShortcuts"
    static var approvals: [String] { UserDefaults.standard.stringArray(forKey: preference) ?? [] }

    @MainActor static func allowed() -> [(ApprovedQuery, SavedQuerySnippet, ConnectionProfile)] {
        guard !WorkspaceLock.shared.locked else { return [] }
        let approved = Set(approvals)
        return WorkspaceStores.library.snippets.compactMap { snippet in
            guard let (entity, profile) = resolve(snippet), approved.contains(entity.id) else { return nil }
            return (entity, snippet, profile)
        }
    }
}

struct ApprovedQueryLookup: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [ApprovedQuery] {
        await ApprovedQuery.allowed().map(\.0).filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [ApprovedQuery] {
        await ApprovedQuery.allowed().map(\.0)
    }
}

struct RunSavedQueryIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Saved Query"
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @Parameter(title: "Saved Query") var query: ApprovedQuery

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let (_, snippet, profile) = ApprovedQuery.allowed().first(where: { $0.0.id == query.id })
        else { throw DatabaseServiceError.readOnlyQueryRequired }
        let table = try await DatabaseService.shared.execute(query: snippet.sql, profile: profile,
                                                            database: snippet.database, policy: .readOnly)
        try Task.checkCancellation()
        guard ApprovedQuery.allowed().contains(where: { $0.0.id == query.id }),
              table.isTruncated != true else { throw DatabaseServiceError.unsupported }
        var json = "{\"columns\":[" + table.columns.map { DataTransferCodec.jsonString($0.name) }.joined(separator: ",") + "],\"rows\":["
        for (index, row) in table.rows.enumerated() {
            if index > 0 { json += "," }
            json += "[" + row.cells.map(DataTransferCodec.jsonValue).joined(separator: ",") + "]"
            guard json.utf8.count <= 1_048_574 else { throw DataTransferError.recordTooLarge }
        }
        return .result(value: json + "]}")
    }
}

struct ShortcutPermissions: View {
    @EnvironmentObject private var library: WorkspaceLibraryStore
    @EnvironmentObject private var bookmarks: BookmarkStore
    @State private var approvals = ApprovedQuery.approvals

    var body: some View {
        PortbaseSheet(L10n.text("Apple Shortcuts")) {
            Form {
                Text("Only single queries without parameters on read-only SQL connections qualify. Shortcuts receives unmasked JSON.")
                ForEach(library.snippets) { snippet in
                    if let profile = bookmarks.bookmark(with: snippet.bookmarkID), let (entity, _) = ApprovedQuery.resolve(snippet) {
                        Toggle(isOn: Binding(get: { approvals.contains(entity.id) }, set: { enabled in
                            approvals.removeAll { $0 == entity.id }
                            if enabled { approvals.append(entity.id) }
                            UserDefaults.standard.set(approvals, forKey: ApprovedQuery.preference)
                        })) {
                            VStack(alignment: .leading) {
                                Text(verbatim: snippet.title)
                                Text(verbatim: profile.name + " · " + (snippet.database ?? profile.defaultDatabase)).foregroundStyle(.secondary)
                                Text(verbatim: snippet.sql).font(.codeCaption).textSelection(.enabled)
                            }
                        }
                    }
                }
                Button("Revoke All", role: .destructive) {
                    approvals = []
                    UserDefaults.standard.removeObject(forKey: ApprovedQuery.preference)
                }.disabled(approvals.isEmpty)
            }.portbaseForm()
        }
        .portbaseDesktopSheetSize(width: 620, height: 470)
    }
}
