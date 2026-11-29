import Foundation
import Crypto
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import NIOSSH

struct SSHTunnelEndpoint: Sendable {
    let host: String
    let port: Int
    let serverHostname: String
}

enum SSHTunnelError: LocalizedError {
    case missingSSHHost
    case invalidSSHPort
    case missingBastion
    case missingSSHUsername
    case missingSSHCredential
    case missingOriginatorAddress
    case missingLocalPort
    case sshConnectionClosed
    case invalidChannelType
    case invalidData
    case invalidPrivateKey
    /// An encrypted key whose cipher isn't one of OpenSSH's AES modes.
    case privateKeyCipherUnsupported(String)
    case privateKeyPassphraseRequired
    case privateKeyPassphraseIncorrect
    case privateKeyAuthenticationNotSupported
    case passwordAuthenticationNotSupported
    case authenticationTimedOut
    case hostKeyChanged(host: String, expected: String, actual: String)

    var errorDescription: String? {
        switch self {
        case .missingSSHHost: L10n.text("Enter an SSH host before connecting through a tunnel.")
        case .invalidSSHPort: L10n.text("Enter an SSH port from 1 to 65535.")
        case .missingBastion: L10n.text("The saved SSH bastion is unavailable. Choose a bastion in the connection editor.")
        case .missingSSHUsername: L10n.text("Enter an SSH username before connecting through a tunnel.")
        case .missingSSHCredential: L10n.text("Enter an SSH password or private key before connecting through a tunnel.")
        case .missingOriginatorAddress: L10n.text("The local tunnel connection did not provide an originator address.")
        case .missingLocalPort: L10n.text("The SSH tunnel did not expose a local forwarding port.")
        case .sshConnectionClosed: L10n.text("The SSH connection closed before authentication completed.")
        case .invalidChannelType: L10n.text("The SSH server did not open a direct TCP forwarding channel.")
        case .invalidData: L10n.text("The SSH tunnel received unexpected channel data.")
        case .invalidPrivateKey: L10n.text("The SSH private key could not be read. Use an OpenSSH Ed25519 or ECDSA private key.")
        case .privateKeyCipherUnsupported(let cipher):
            L10n.format("This SSH private key is encrypted with %@, which Portbase can't decrypt. Change its passphrase with ssh-keygen -p to re-encrypt it with aes256-ctr.", cipher)
        case .privateKeyPassphraseRequired: L10n.text("This SSH private key is encrypted. Enter its passphrase in the connection.")
        case .privateKeyPassphraseIncorrect: L10n.text("The SSH key passphrase is incorrect.")
        case .privateKeyAuthenticationNotSupported: L10n.text("The SSH server does not support private-key authentication for this account.")
        case .passwordAuthenticationNotSupported: L10n.text("The SSH server does not support password authentication for this account.")
        case .authenticationTimedOut: L10n.text("SSH authentication timed out. Check the tunnel host, credentials, and network connection.")
        case .hostKeyChanged(let host, let expected, let actual):
            L10n.format("The SSH host key for %1$@ changed. Expected %2$@, received %3$@.", host, expected, actual)
        }
    }
}

protocol SSHTunnelHostKeyStore: Sendable {
    func fingerprint(for hostKey: String) -> String?
    func setFingerprint(_ fingerprint: String, for hostKey: String)
}

/// Host keys trusted for the life of the process only.
final class SSHTunnelMemoryHostKeyStore: SSHTunnelHostKeyStore, @unchecked Sendable {
    private let fingerprints = NIOLockedValueBox<[String: String]>([:])

    func fingerprint(for hostKey: String) -> String? { fingerprints.withLockedValue { $0[hostKey] } }
    func setFingerprint(_ fingerprint: String, for hostKey: String) { fingerprints.withLockedValue { $0[hostKey] = fingerprint } }
}

actor SSHTunnelService {
    /// A test run trusts its throwaway servers in memory, never in the Keychain.
    static let shared = SSHTunnelService(hostKeyStore: WorkspaceFileStore.isTestHost ? SSHTunnelMemoryHostKeyStore() : SSHTunnelSyncingHostKeyStore.shared)

    private var tunnels: [TunnelKey: Tunnel] = [:]
    private var openings: [TunnelKey: TunnelOpening] = [:]
    private var profileGenerations: [UUID: Int] = [:]
    private let hostKeyStore: SSHTunnelHostKeyStore

    init(hostKeyStore: SSHTunnelHostKeyStore = SSHTunnelSyncingHostKeyStore.shared) {
        self.hostKeyStore = hostKeyStore
    }

    func endpoint(for profile: ConnectionProfile, eventLoopGroup: EventLoopGroup) async throws -> SSHTunnelEndpoint {
        guard profile.usesSSHTunnel else {
            return SSHTunnelEndpoint(host: profile.host, port: profile.port, serverHostname: profile.host)
        }

        let currentGeneration = profileGenerations[profile.id]
        ConnectionDiagnostics.current?.mark(.sshConnection)
        let login = profile.sshBastionID == nil ? SSHLogin(profile) : try await SSHBastionStore.shared.login(for: profile)
        try Task.checkCancellation()
        try login.validate()
        let key = TunnelKey(profile: profile, login: login)
        if let tunnel = tunnels[key], tunnel.isActive {
            return tunnel.endpoint
        }
        if let opening = openings[key] {
            let tunnel = try await opening.task.value
            return try await adopt(tunnel, for: key, opening: opening)
        }
        guard profileGenerations[key.profileID] == currentGeneration else { throw CancellationError() }

        let generation = (profileGenerations[key.profileID] ?? 0) + 1
        profileGenerations[key.profileID] = generation
        let replacedKeys = tunnels.keys.filter { $0.profileID == key.profileID }
        for replacedKey in replacedKeys {
            if let staleTunnel = tunnels.removeValue(forKey: replacedKey) {
                await staleTunnel.close()
            }
        }
        let replacedOpenings = openings.keys.filter { $0.profileID == key.profileID }
        for replacedKey in replacedOpenings {
            openings.removeValue(forKey: replacedKey)?.task.cancel()
        }

        let openingID = UUID()
        let task = Task { try await self.openTunnel(login: login, key: key, eventLoopGroup: eventLoopGroup) }
        let opening = TunnelOpening(id: openingID, generation: generation, task: task)
        openings[key] = opening
        do {
            let tunnel = try await task.value
            return try await adopt(tunnel, for: key, opening: opening)
        } catch {
            if openings[key]?.id == openingID {
                openings.removeValue(forKey: key)
            }
            throw error
        }
    }

    private func adopt(_ tunnel: Tunnel, for key: TunnelKey, opening: TunnelOpening) async throws -> SSHTunnelEndpoint {
        if openings[key]?.id == opening.id {
            openings.removeValue(forKey: key)
        }
        guard profileGenerations[key.profileID] == opening.generation else {
            await tunnel.close()
            throw CancellationError()
        }
        if let existing = tunnels[key], existing.isActive {
            if existing !== tunnel { await tunnel.close() }
            return existing.endpoint
        }
        tunnels[key] = tunnel
        return tunnel.endpoint
    }

    func close(profileID: UUID) async {
        profileGenerations[profileID, default: 0] += 1
        for key in openings.keys.filter({ $0.profileID == profileID }) {
            openings.removeValue(forKey: key)?.task.cancel()
        }
        let matchingKeys = tunnels.keys.filter { $0.profileID == profileID }
        for key in matchingKeys {
            if let tunnel = tunnels.removeValue(forKey: key) {
                await tunnel.close()
            }
        }
    }

    func closeDiagnosticTunnel(profileID: UUID) async {
        await close(profileID: profileID)
        profileGenerations.removeValue(forKey: profileID)
    }

    func close(bastionID: UUID) async {
        let profileIDs = Set((Array(tunnels.keys) + Array(openings.keys))
            .filter { $0.bastionID == bastionID }.map(\.profileID))
        for id in profileIDs { await close(profileID: id) }
    }

    func closeAll() async {
        let profileIDs = Set(tunnels.keys.map(\.profileID) + openings.keys.map(\.profileID))
        for profileID in profileIDs { profileGenerations[profileID, default: 0] += 1 }
        openings.values.forEach { $0.task.cancel() }
        openings.removeAll()
        let activeTunnels = Array(tunnels.values)
        tunnels.removeAll()
        for tunnel in activeTunnels {
            await tunnel.close()
        }
    }

    nonisolated func authenticate(
        _ login: SSHLogin,
        eventLoopGroup: EventLoopGroup
    ) async throws -> Channel {
        try login.validate()
        ConnectionDiagnostics.current?.mark(.sshAuthentication)
        let authDelegate = try SSHTunnelAuthDelegate(
            username: login.username,
            password: login.password,
            privateKey: login.privateKey,
            passphrase: login.passphrase
        )
        let serverAuthDelegate = SSHTunnelKnownHostKeyDelegate(
            host: SSHTunnelSyncingHostKeyStore.storeKey(host: login.host, port: login.port),
            store: hostKeyStore
        )
        let authReady = NIOLockedValueBox<EventLoopPromise<Void>?>(nil)
        let authCompleted = NIOLockedValueBox(false)
        ConnectionDiagnostics.current?.mark(.sshConnection)
        let sshChannel = try await ClientBootstrap(group: eventLoopGroup)
            .connectTimeout(.seconds(10))
            .probingIdleConnections()
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let authPromise = channel.eventLoop.makePromise(of: Void.self)
                    authReady.withLockedValue { $0 = authPromise }
                    let handler = NIOSSHHandler(
                        role: .client(.init(
                            userAuthDelegate: authDelegate,
                            serverAuthDelegate: serverAuthDelegate
                        )),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(
                        SSHTunnelAuthReadyHandler(promise: authPromise, completed: authCompleted)
                    )
                    try channel.pipeline.syncOperations.addHandler(SSHTunnelErrorHandler())
                }
            }
            .connect(host: login.host, port: login.port)
            .get()

        do {
            try Task.checkCancellation()
            ConnectionDiagnostics.current?.mark(.sshAuthentication)
            guard let authPromise = authReady.withLockedValue({ $0 }) else {
                throw SSHTunnelError.sshConnectionClosed
            }
            let authTimeout = sshChannel.eventLoop.scheduleTask(in: .seconds(15)) {
                let shouldFail = authCompleted.withLockedValue { completed in
                    guard !completed else { return false }
                    completed = true
                    return true
                }
                if shouldFail {
                    authPromise.fail(SSHTunnelError.authenticationTimedOut)
                    sshChannel.close(promise: nil)
                }
            }
            defer { authTimeout.cancel() }
            try await withTaskCancellationHandler {
                try await authPromise.futureResult.get()
            } onCancel: {
                sshChannel.close(promise: nil)
            }
            try Task.checkCancellation()
            try serverAuthDelegate.commitPendingFingerprint()
            return sshChannel
        } catch {
            try? await sshChannel.close().get()
            throw error
        }
    }

    private func openTunnel(login: SSHLogin, key: TunnelKey, eventLoopGroup: EventLoopGroup) async throws -> Tunnel {
        let sshChannel = try await authenticate(login, eventLoopGroup: eventLoopGroup)
        let diagnostics = ConnectionDiagnostics.current
        diagnostics?.mark(.sshForwarding)
        let targetHost = key.databaseHost
        let targetPort = key.databasePort

        let serverChannel: Channel
        do {
            serverChannel = try await ServerBootstrap(group: sshChannel.eventLoop)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelInitializer { inboundChannel in
                    guard let originatorAddress = inboundChannel.remoteAddress else {
                        return inboundChannel.eventLoop.makeFailedFuture(SSHTunnelError.missingOriginatorAddress)
                    }
                    let sshHandler: NIOSSHHandler
                    do {
                        sshHandler = try sshChannel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                    } catch {
                        diagnostics?.forwardFailed(error)
                        return inboundChannel.eventLoop.makeFailedFuture(error)
                    }

                    let promise = inboundChannel.eventLoop.makePromise(of: Channel.self)
                    let directTCPIP = SSHChannelType.DirectTCPIP(
                        targetHost: targetHost,
                        targetPort: targetPort,
                        originatorAddress: originatorAddress
                    )

                    sshHandler.createChannel(promise, channelType: .directTCPIP(directTCPIP)) { sshChildChannel, channelType in
                        guard case .directTCPIP = channelType else {
                            return sshChildChannel.eventLoop.makeFailedFuture(SSHTunnelError.invalidChannelType)
                        }

                        return sshChildChannel.eventLoop.makeCompletedFuture {
                            let (sshSide, localSide) = SSHTunnelGlueHandler.matchedPair()
                            try sshChildChannel.pipeline.syncOperations.addHandler(SSHTunnelSSHWrapperHandler())
                            try sshChildChannel.pipeline.syncOperations.addHandler(sshSide)
                            try inboundChannel.pipeline.syncOperations.addHandler(localSide)
                        }
                    }

                    return promise.futureResult.map { _ in
                        diagnostics?.forwardOpened()
                    }.flatMapErrorThrowing { error in
                        diagnostics?.forwardFailed(error)
                        throw error
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .get()
        } catch {
            try? await sshChannel.close().get()
            throw error
        }

        guard let localPort = serverChannel.localAddress?.port else {
            try? await serverChannel.close().get()
            try? await sshChannel.close().get()
            throw SSHTunnelError.missingLocalPort
        }

        return Tunnel(
            endpoint: SSHTunnelEndpoint(host: "127.0.0.1", port: localPort, serverHostname: key.databaseHost),
            sshChannel: sshChannel,
            serverChannel: serverChannel
        )
    }
}

private struct TunnelOpening: @unchecked Sendable {
    let id: UUID
    let generation: Int
    let task: Task<Tunnel, Error>
}

private struct TunnelKey: Hashable {
    let profileID: UUID
    let bastionID: UUID?
    let engine: DatabaseEngine
    let databaseHost: String
    let databasePort: Int
    let sshHost: String
    let sshPort: Int
    let sshUsername: String
    let credentialDigest: SHA256Digest

    init(profile: ConnectionProfile, login: SSHLogin) {
        self.profileID = profile.id
        self.bastionID = profile.sshBastionID
        self.engine = profile.engine
        self.databaseHost = profile.host
        self.databasePort = profile.port
        self.sshHost = login.host
        self.sshPort = login.port
        self.sshUsername = login.username
        var digest = SHA256()
        for value in [login.password, login.privateKey, login.passphrase] {
            digest.update(data: Data("\(value.utf8.count):".utf8))
            digest.update(data: Data(value.utf8))
        }
        self.credentialDigest = digest.finalize()
    }
}

private final class Tunnel: @unchecked Sendable {
    let endpoint: SSHTunnelEndpoint
    private let sshChannel: Channel
    private let serverChannel: Channel

    init(endpoint: SSHTunnelEndpoint, sshChannel: Channel, serverChannel: Channel) {
        self.endpoint = endpoint
        self.sshChannel = sshChannel
        self.serverChannel = serverChannel
    }

    var isActive: Bool {
        sshChannel.isActive && serverChannel.isActive
    }

    func close() async {
        try? await serverChannel.close().get()
        try? await sshChannel.close().get()
    }
}

private final class SSHTunnelKnownHostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, Sendable {
    private static let pinLock = NIOLockedValueBox(())
    private let host: String
    private let store: SSHTunnelHostKeyStore
    private let pendingFingerprint = NIOLockedValueBox<String?>(nil)

    init(host: String, store: SSHTunnelHostKeyStore) {
        self.host = host
        self.store = store
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let fingerprint = SSHTunnelHostKeyFingerprint.sha256(for: hostKey)
        if let expected = store.fingerprint(for: host) {
            if expected == fingerprint {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(SSHTunnelError.hostKeyChanged(
                    host: host,
                    expected: expected,
                    actual: fingerprint
                ))
            }
            return
        }

        pendingFingerprint.withLockedValue { $0 = fingerprint }
        validationCompletePromise.succeed(())
    }

    func commitPendingFingerprint() throws {
        guard let fingerprint = pendingFingerprint.withLockedValue({ value -> String? in
            defer { value = nil }
            return value
        }) else { return }
        try Self.pinLock.withLockedValue { _ in
            if let expected = store.fingerprint(for: host) {
                guard expected == fingerprint else {
                    throw SSHTunnelError.hostKeyChanged(host: host, expected: expected, actual: fingerprint)
                }
                return
            }
            store.setFingerprint(fingerprint, for: host)
        }
    }
}

private final class SSHTunnelAuthDelegate: NIOSSHClientUserAuthenticationDelegate, Sendable {
    private let username: String
    private let password: String
    private let privateKey: NIOSSHPrivateKey?
    private let attemptedKey = NIOLockedValueBox(false)
    private let attemptedPassword = NIOLockedValueBox(false)

    init(username: String, password: String, privateKey privateKeyText: String, passphrase: String = "") throws {
        self.username = username
        self.password = password
        self.privateKey = try SSHTunnelPrivateKeyParser.parse(privateKeyText, passphrase: passphrase)
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        if availableMethods.contains(.publicKey), let privateKey, attemptOnce(attemptedKey) {
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "ssh-connection",
                offer: .privateKey(.init(privateKey: privateKey))
            ))
            return
        }

        if !password.isEmpty, availableMethods.contains(.password), attemptOnce(attemptedPassword) {
            nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "ssh-connection",
                offer: .password(.init(password: password))
            ))
            return
        }

        if privateKey != nil, !availableMethods.contains(.publicKey), password.isEmpty {
            nextChallengePromise.fail(SSHTunnelError.privateKeyAuthenticationNotSupported)
            return
        }

        if !password.isEmpty, !availableMethods.contains(.password), privateKey == nil {
            nextChallengePromise.fail(SSHTunnelError.passwordAuthenticationNotSupported)
            return
        }

        nextChallengePromise.succeed(nil)
    }

    private func attemptOnce(_ attempted: NIOLockedValueBox<Bool>) -> Bool {
        attempted.withLockedValue { value in
            guard !value else { return false }
            value = true
            return true
        }
    }
}

private struct SSHTunnelHostKeyFingerprint {
    static func sha256(for key: NIOSSHPublicKey) -> String {
        let openSSHKey = String(openSSHPublicKey: key)
        let parts = openSSHKey.split(separator: " ")
        let blob = parts.count >= 2 ? Data(base64Encoded: String(parts[1])) : nil
        let digest = SHA256.hash(data: blob ?? Data(openSSHKey.utf8))
        return "SHA256:" + Data(digest).base64EncodedString().trimmingCharacters(in: CharacterSet(charactersIn: "="))
    }
}

final class SSHTunnelUserDefaultsHostKeyStore: SSHTunnelHostKeyStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let storageKey: String
    private let lock = NIOLock()

    init(defaults: UserDefaults = .standard, storageKey: String = "portsql.ssh.knownHosts.v1") {
        self.defaults = defaults
        self.storageKey = storageKey
    }

    func fingerprint(for hostKey: String) -> String? {
        lock.withLock {
            defaults.dictionary(forKey: storageKey)?[hostKey] as? String
        }
    }

    func setFingerprint(_ fingerprint: String, for hostKey: String) {
        lock.withLock {
            var hosts = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
            hosts[hostKey] = fingerprint
            defaults.set(hosts, forKey: storageKey)
        }
    }

    func removeFingerprint(for hostKey: String) {
        lock.withLock {
            var hosts = defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]
            hosts.removeValue(forKey: hostKey)
            defaults.set(hosts, forKey: storageKey)
        }
    }

    var hosts: [String] {
        lock.withLock { Array((defaults.dictionary(forKey: storageKey) ?? [:]).keys) }
    }
}

enum SSHTunnelPrivateKeyParser {
    static func parse(_ text: String, passphrase: String = "") throws -> NIOSSHPrivateKey? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.contains("BEGIN OPENSSH PRIVATE KEY") {
            return try parseOpenSSHPrivateKey(trimmed, passphrase: passphrase)
        }

        throw SSHTunnelError.invalidPrivateKey
    }

    /// Whether an OpenSSH private key is protected by a passphrase, read from its header without decrypting it.
    static func isEncrypted(_ text: String) -> Bool {
        let base64 = text.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard let data = Data(base64Encoded: base64) else { return false }
        var reader = SSHBinaryReader(data: data)
        guard (try? reader.readCString()) == "openssh-key-v1", let cipher = try? reader.readString() else { return false }
        return cipher != "none"
    }

    /// OpenSSH's ciphers for private keys: key and IV sizes, and whether a GCM tag follows the data.
    private static let ciphers: [String: (key: Int, iv: Int, gcm: Bool)] = [
        "aes128-ctr": (16, 16, false), "aes192-ctr": (24, 16, false), "aes256-ctr": (32, 16, false),
        "aes128-gcm@openssh.com": (16, 12, true), "aes256-gcm@openssh.com": (32, 12, true),
    ]

    private static func parseOpenSSHPrivateKey(_ text: String, passphrase: String) throws -> NIOSSHPrivateKey {
        let base64 = text
            .split(whereSeparator: \.isNewline)
            .filter { !$0.hasPrefix("-----") }
            .joined()

        guard let data = Data(base64Encoded: base64) else {
            throw SSHTunnelError.invalidPrivateKey
        }

        var reader = SSHBinaryReader(data: data)
        guard try reader.readCString() == "openssh-key-v1" else {
            throw SSHTunnelError.invalidPrivateKey
        }

        let cipherName = try reader.readString()
        let kdfName = try reader.readString()
        let kdfOptions = try reader.readDataString()
        let keyCount = try reader.readUInt32()

        guard keyCount == 1 else {
            throw SSHTunnelError.invalidPrivateKey
        }

        _ = try reader.readDataString()
        var privateSection = try reader.readDataString()
        if cipherName != "none" || kdfName != "none" {
            guard let cipher = ciphers[cipherName] else { throw SSHTunnelError.privateKeyCipherUnsupported(cipherName) }
            guard kdfName == "bcrypt" else { throw SSHTunnelError.invalidPrivateKey }
            guard !passphrase.isEmpty else { throw SSHTunnelError.privateKeyPassphraseRequired }
            var options = SSHBinaryReader(data: kdfOptions)
            let salt = try options.readDataString()
            let rounds = Int(try options.readUInt32())
            // Rounds above OpenSSH's own ranges would only stall the connection.
            guard (1...1_000).contains(rounds), privateSection.count.isMultiple(of: 16) else { throw SSHTunnelError.invalidPrivateKey }
            let material: Data
            do {
                material = try BcryptPBKDF.derive(passphrase: Data(passphrase.utf8), salt: salt, rounds: rounds, length: cipher.key + cipher.iv)
            } catch { throw SSHTunnelError.invalidPrivateKey }
            let key = material.prefix(cipher.key), iv = material.suffix(cipher.iv)
            if cipher.gcm {
                let tag = try reader.readBytes(16)
                do {
                    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: privateSection, tag: tag)
                    privateSection = try AES.GCM.open(box, using: SymmetricKey(data: key))
                } catch { throw SSHTunnelError.privateKeyPassphraseIncorrect }
            } else {
                privateSection = try SSHKeyCipher.aesCTR(privateSection, key: Data(key), iv: Data(iv))
            }
        }

        var privateReader = SSHBinaryReader(data: privateSection)
        let check1 = try privateReader.readUInt32()
        let check2 = try privateReader.readUInt32()
        guard check1 == check2 else {
            // Decrypting with the wrong passphrase leaves these two check words unequal.
            throw cipherName == "none" ? SSHTunnelError.invalidPrivateKey : SSHTunnelError.privateKeyPassphraseIncorrect
        }

        let keyType = try privateReader.readString()
        switch keyType {
        case "ssh-ed25519":
            _ = try privateReader.readDataString()
            let privateAndPublic = try privateReader.readDataString()
            guard privateAndPublic.count >= 32 else {
                throw SSHTunnelError.invalidPrivateKey
            }
            return try NIOSSHPrivateKey(ed25519Key: .init(rawRepresentation: privateAndPublic.prefix(32)))
        case "ecdsa-sha2-nistp256":
            try validateCurve("nistp256", reader: &privateReader)
            let scalar = try fixedWidthScalar(from: privateReader.readDataString(), size: 32)
            return try NIOSSHPrivateKey(p256Key: .init(rawRepresentation: scalar))
        case "ecdsa-sha2-nistp384":
            try validateCurve("nistp384", reader: &privateReader)
            let scalar = try fixedWidthScalar(from: privateReader.readDataString(), size: 48)
            return try NIOSSHPrivateKey(p384Key: .init(rawRepresentation: scalar))
        case "ecdsa-sha2-nistp521":
            try validateCurve("nistp521", reader: &privateReader)
            let scalar = try fixedWidthScalar(from: privateReader.readDataString(), size: 66)
            return try NIOSSHPrivateKey(p521Key: .init(rawRepresentation: scalar))
        default:
            throw SSHTunnelError.invalidPrivateKey
        }
    }

    private static func validateCurve(_ expected: String, reader: inout SSHBinaryReader) throws {
        let curve = try reader.readString()
        guard curve == expected else {
            throw SSHTunnelError.invalidPrivateKey
        }
        _ = try reader.readDataString()
    }

    private static func fixedWidthScalar(from mpint: Data, size: Int) throws -> Data {
        var bytes = Array(mpint)
        while bytes.count > size, bytes.first == 0 {
            bytes.removeFirst()
        }
        guard bytes.count <= size else {
            throw SSHTunnelError.invalidPrivateKey
        }
        if bytes.count < size {
            bytes.insert(contentsOf: repeatElement(0, count: size - bytes.count), at: 0)
        }
        return Data(bytes)
    }
}

private struct SSHBinaryReader {
    private let data: Data
    private var offset = 0

    init(data: Data) {
        self.data = data
    }

    mutating func readCString() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else {
            throw SSHTunnelError.invalidPrivateKey
        }
        let bytes = data[offset..<end]
        offset = data.index(after: end)
        return String(decoding: bytes, as: UTF8.self)
    }

    mutating func readString() throws -> String {
        String(decoding: try readDataString(), as: UTF8.self)
    }

    mutating func readDataString() throws -> Data {
        let length = Int(try readUInt32())
        guard length >= 0, offset + length <= data.count else {
            throw SSHTunnelError.invalidPrivateKey
        }
        let end = offset + length
        let value = data[offset..<end]
        offset = end
        return Data(value)
    }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else { throw SSHTunnelError.invalidPrivateKey }
        defer { offset += count }
        return Data(data[offset..<offset + count])
    }

    mutating func readUInt32() throws -> UInt32 {
        guard offset + 4 <= data.count else {
            throw SSHTunnelError.invalidPrivateKey
        }
        let value = data[offset..<offset + 4].reduce(UInt32(0)) { partial, byte in
            (partial << 8) | UInt32(byte)
        }
        offset += 4
        return value
    }
}

private final class SSHTunnelAuthReadyHandler: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = Any

    private let promise: EventLoopPromise<Void>
    private let completed: NIOLockedValueBox<Bool>

    init(promise: EventLoopPromise<Void>, completed: NIOLockedValueBox<Bool>) {
        self.promise = promise
        self.completed = completed
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            complete {
                promise.succeed(())
            }
            context.pipeline.removeHandler(self, promise: nil)
            return
        }

        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        complete {
            promise.fail(error)
        }
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        complete {
            promise.fail(SSHTunnelError.sshConnectionClosed)
        }
        context.fireChannelInactive()
    }

    private func complete(_ body: () -> Void) {
        let shouldComplete = completed.withLockedValue { value in
            guard !value else { return false }
            value = true
            return true
        }
        if shouldComplete {
            body()
        }
    }
}

private final class SSHTunnelErrorHandler: ChannelInboundHandler {
    typealias InboundIn = Any

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

private final class SSHTunnelSSHWrapperHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .channel = data.type, case .byteBuffer(let buffer) = data.data else {
            context.fireErrorCaught(SSHTunnelError.invalidData)
            return
        }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        let wrapped = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        context.write(wrapOutboundOut(wrapped), promise: promise)
    }
}

private final class SSHTunnelGlueHandler {
    private var partner: SSHTunnelGlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    private init() {}

    static func matchedPair() -> (SSHTunnelGlueHandler, SSHTunnelGlueHandler) {
        let first = SSHTunnelGlueHandler()
        let second = SSHTunnelGlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    private func partnerWrite(_ data: NIOAny) {
        context?.write(data, promise: nil)
    }

    private func partnerFlush() {
        context?.flush()
    }

    private func partnerWriteEOF() {
        context?.close(mode: .output, promise: nil)
    }

    private func partnerCloseFull() {
        context?.close(promise: nil)
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool {
        context?.channel.isWritable ?? false
    }
}

extension SSHTunnelGlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        self.partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, case .inputClosed = event {
            partner?.partnerWriteEOF()
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
