import Foundation

struct SSHBastion: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String
    var host: String
    var port: Int
    var username: String
}

struct SSHLogin: Sendable {
    let host: String
    let port: Int
    let username: String
    let password: String
    let privateKey: String
    let passphrase: String

    init(host: String, port: Int, username: String, password: String = "", privateKey: String = "", passphrase: String = "") {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.username = username.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.privateKey = privateKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.passphrase = passphrase
    }

    init(_ profile: ConnectionProfile) {
        self.init(host: profile.sshHost, port: profile.sshPort, username: profile.sshUsername,
                  password: profile.sshPassword, privateKey: profile.sshPrivateKey, passphrase: profile.sshPassphrase)
    }

    var address: String {
        Self.address(host: host, port: port, username: username)
    }

    static func address(host: String, port: Int, username: String) -> String {
        let hostname = host.contains(":") ? "[\(host)]" : host
        return "\(username)@\(hostname):\(port)"
    }

    func validate() throws {
        try validateAddress()
        guard !password.isEmpty || !privateKey.isEmpty else { throw SSHTunnelError.missingSSHCredential }
    }

    func validateAddress() throws {
        guard !host.isEmpty else { throw SSHTunnelError.missingSSHHost }
        guard (1...65_535).contains(port) else { throw SSHTunnelError.invalidSSHPort }
        guard !username.isEmpty else { throw SSHTunnelError.missingSSHUsername }
    }
}

@MainActor
final class SSHBastionStore: ObservableObject {
    static let shared = SSHBastionStore(cloud: WorkspaceFileStore.isTestHost ? nil : SystemWorkspaceCloudStorage())

    @Published private(set) var bastions: [SSHBastion] = []
    @Published private(set) var errorMessage: String?
    private let collection: WorkspaceCloudCollection<SSHBastion>

    init(
        directory: URL = WorkspaceFileStore.directory,
        cloud: (any WorkspaceCloudStorage)?
    ) {
        collection = WorkspaceCloudCollection(
            key: "portsql.ssh-bastions.v1",
            url: directory.appendingPathComponent("ssh-bastions.json"),
            initial: [],
            initialDate: { _ in .distantPast },
            cloud: cloud,
            quotaMessage: L10n.text("SSH bastions are saved on this device. The library exceeds the iCloud sync limit.")
        )
        bastions = sorted(collection.state.values)
        synchronize()
        if cloud is SystemWorkspaceCloudStorage {
            NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.synchronize() }
            }
        }
    }

    func bastion(with id: UUID) -> SSHBastion? {
        bastions.first { $0.id == id }
    }

    func login(for profile: ConnectionProfile) throws -> SSHLogin {
        guard let bastionID = profile.sshBastionID else { return SSHLogin(profile) }
        guard let bastion = bastion(with: bastionID) else { throw SSHTunnelError.missingBastion }
        return storedLogin(for: bastion)
    }

    func draft(for bastion: SSHBastion? = nil) -> ConnectionProfile {
        let login = bastion.map(storedLogin(for:)) ?? SSHLogin(host: "", port: 22, username: "")
        return ConnectionProfile(
            id: bastion?.id ?? UUID(), name: bastion?.name ?? "", engine: .postgresql, host: "", port: 5432,
            username: "", password: "", defaultDatabase: "", usesSSHTunnel: true,
            sshHost: login.host, sshPort: login.port, sshUsername: login.username,
            sshPassword: login.password, sshPrivateKey: login.privateKey, sshPassphrase: login.passphrase
        )
    }

    private func storedLogin(for bastion: SSHBastion) -> SSHLogin {
        SSHLogin(host: bastion.host, port: bastion.port, username: bastion.username,
                 password: KeychainService.secret(.sshPassword, for: bastion.id),
                 privateKey: KeychainService.secret(.sshPrivateKey, for: bastion.id),
                 passphrase: KeychainService.secret(.sshPassphrase, for: bastion.id))
    }

    func save(_ draft: ConnectionProfile, from original: ConnectionProfile) throws {
        let login = SSHLogin(draft)
        let previous = bastion(with: original.id)
        if previous == nil,
           collection.state.records.contains(where: { $0.id == original.id && $0.value == nil }) {
            throw SSHTunnelError.missingBastion
        }
        let priorLogin = SSHLogin(original)
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = SSHBastion(
            id: draft.id, name: draft.name == original.name ? previous?.name ?? name : name,
            host: login.host == priorLogin.host ? previous?.host ?? login.host : login.host,
            port: login.port == priorLogin.port ? previous?.port ?? login.port : login.port,
            username: login.username == priorLogin.username ? previous?.username ?? login.username : login.username
        )
        try SSHLogin(host: updated.host, port: updated.port, username: updated.username).validateAddress()
        let values = bastions.filter { $0.id != updated.id } + [updated]
        guard collection.save(values, requiresLocalWrite: true) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if draft.sshPassword != original.sshPassword {
            KeychainService.setSecret(login.password, kind: .sshPassword, for: updated.id)
        }
        if draft.sshPrivateKey != original.sshPrivateKey {
            KeychainService.setSecret(login.privateKey, kind: .sshPrivateKey, for: updated.id)
        }
        if draft.sshPassphrase != original.sshPassphrase {
            KeychainService.setSecret(login.passphrase, kind: .sshPassphrase, for: updated.id)
        }
        bastions = sorted(collection.state.values)
        errorMessage = collection.errorMessage
    }

    func delete(_ id: UUID) {
        let saved = collection.save(bastions.filter { $0.id != id }, requiresLocalWrite: true)
        bastions = sorted(collection.state.values)
        errorMessage = collection.errorMessage
        if saved {
            KeychainService.deleteAllSecrets(for: id)
            Task { await SSHTunnelService.shared.close(bastionID: id) }
        }
    }

    func synchronize() {
        let previous = bastions
        if let merged = collection.mergeCloud() {
            bastions = sorted(merged)
            let ids = Set(merged.map(\.id))
            for item in previous where !ids.contains(item.id) {
                KeychainService.deleteLocalSecrets(for: item.id)
                Task { await SSHTunnelService.shared.close(bastionID: item.id) }
            }
        }
        errorMessage = collection.errorMessage
    }

    private func sorted(_ values: [SSHBastion]) -> [SSHBastion] {
        values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }
}
