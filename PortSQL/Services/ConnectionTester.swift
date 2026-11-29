import Foundation
import MySQLNIO
import NIOConcurrencyHelpers
import NIOSSL
import PostgresNIO

/// Verifies a profile before it is saved, using only read-only requests.
enum ConnectionTester {
    struct Success: Equatable {
        let duration: TimeInterval
        let databaseCount: Int?
    }

    static func test(_ profile: ConnectionProfile) async throws -> Success {
        let started = ProcessInfo.processInfo.systemUptime
        var candidate = profile
        if candidate.usesSSHTunnel { candidate.id = UUID() }
        let diagnostics = ConnectionDiagnostics()
        do {
            let count = try await ConnectionDiagnostics.$current.withValue(diagnostics) {
                try await checkDatabase(candidate)
            }
            if candidate.usesSSHTunnel { await SSHTunnelService.shared.closeDiagnosticTunnel(profileID: candidate.id) }
            return Success(duration: max(0, ProcessInfo.processInfo.systemUptime - started), databaseCount: count)
        } catch {
            if candidate.usesSSHTunnel { await SSHTunnelService.shared.closeDiagnosticTunnel(profileID: candidate.id) }
            try Task.checkCancellation()
            throw diagnostics.failure(error)
        }
    }

    private static func checkDatabase(_ profile: ConnectionProfile) async throws -> Int? {
        if profile.engine.isLocal { ConnectionDiagnostics.current?.mark(.databaseCheck) }
        if profile.engine == .redis {
            // Redis database numbers are configured, not listed, so ask the server directly.
            _ = try await DatabaseService.shared.execute(query: "PING", profile: profile,
                                                         database: profile.trimmedDefaultDatabase.isEmpty ? "0" : profile.trimmedDefaultDatabase,
                                                         policy: .readOnly)
            return nil
        }
        return try await DatabaseService.shared.listDatabases(profile: profile).count
    }

    static func summary(_ success: Success) -> String {
        let time = WorkspaceActivityService.durationLabel(success.duration)
        guard let count = success.databaseCount else { return L10n.format("Connected in %@.", time) }
        return L10n.format("Connected in %@. Databases: %d", time, count)
    }
}

final class ConnectionDiagnostics: Sendable {
    enum Stage: Sendable {
        case sshConnection, sshAuthentication, sshForwarding
        case databaseConnection, databaseTLS, databaseLogin, databaseCheck

        var title: String {
            switch self {
            case .sshConnection: L10n.text("SSH connection")
            case .sshAuthentication: L10n.text("SSH authentication")
            case .sshForwarding: L10n.text("SSH forwarding")
            case .databaseConnection: L10n.text("Database connection")
            case .databaseTLS: L10n.text("Database TLS")
            case .databaseLogin: L10n.text("Database sign-in")
            case .databaseCheck: L10n.text("Database check")
            }
        }
    }

    struct Failure: LocalizedError {
        let stage: Stage
        let cause: Error

        var errorDescription: String? { DatabaseErrorFormatter.message(for: cause) }
    }

    @TaskLocal static var current: ConnectionDiagnostics?
    private let state = NIOLockedValueBox((stage: Stage.databaseConnection, forwardingError: (any Error)?.none))

    func mark(_ stage: Stage) {
        state.withLockedValue { $0.stage = stage }
    }

    func forwardOpened() {
        state.withLockedValue {
            if $0.stage == .sshForwarding { $0.stage = .databaseConnection }
            $0.forwardingError = nil
        }
    }

    func forwardFailed(_ error: Error) {
        state.withLockedValue { $0.forwardingError = error }
    }

    func failure(_ error: Error) -> Failure {
        let snapshot = state.withLockedValue { $0 }
        if let forwardingError = snapshot.forwardingError { return Failure(stage: .sshForwarding, cause: forwardingError) }
        let stage = snapshot.stage
        if stage == .sshConnection || stage == .sshAuthentication || stage == .sshForwarding {
            return Failure(stage: stage, cause: error)
        }
        return Failure(stage: Self.databaseStage(error) ?? stage, cause: error)
    }

    private static func databaseStage(_ error: Error) -> Stage? {
        if error is NIOSSLError || error is NIOSSLExtraError { return .databaseTLS }
        if let serviceError = error as? DatabaseServiceError {
            switch serviceError {
            case .tlsIdentityUnavailableThroughTunnel, .tlsUnavailable, .certificateNameMismatch,
                 .privateCACertificateMissing, .privateCACertificateInvalid, .privateCACertificateTooLarge: return .databaseTLS
            default: break
            }
        }
        if let postgresError = error as? PSQLError {
            switch postgresError.code {
            case .sslUnsupported, .failedToAddSSLHandler, .receivedUnencryptedDataAfterSSLRequest: return .databaseTLS
            case .saslError, .unsupportedAuthMechanism, .authMechanismRequiresPassword: return .databaseLogin
            default: break
            }
            if postgresError.serverInfo?[.sqlState]?.hasPrefix("28") == true { return .databaseLogin }
            return postgresError.underlying.flatMap(databaseStage)
        }
        if let mysqlError = error as? MySQLError {
            switch mysqlError {
            case .secureConnectionRequired: return .databaseTLS
            case .unsupportedAuthPlugin, .authPluginDataError: return .databaseLogin
            case .server(let response):
                if response.errorCode == 1045 || response.errorCode == 1698 { return .databaseLogin }
                if response.errorCode == 3159 { return .databaseTLS }
            default: break
            }
        }
        let message = DatabaseErrorFormatter.message(for: error)
        let issue = ConnectionIssue.classify(message)
        if issue.isSecurityIssue { return .databaseTLS }
        if issue.kind == .authentication { return .databaseLogin }
        return nil
    }
}
