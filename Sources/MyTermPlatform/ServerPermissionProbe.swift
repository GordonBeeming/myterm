import MyTermCore

/// Reads and requests privacy grants for the identity that launches shells.
///
/// The app can't answer for the server: macOS attributes a shell's requests to the server's
/// signed bundle, so only a process running as that identity reports what a shell gets.
public protocol ServerPermissionProbing: Sendable {
    /// Reads the grant without prompting, or asks macOS to prompt when `requesting` is true.
    /// A request answers with the state before the person has responded.
    func status(of permission: SystemPermission, requesting: Bool) async -> ServerPermissionAnswer
}

#if DEBUG || MYTERM_RUST_WORKSPACES
import OSLog

/// Asks the running server over its local socket. It never starts a server: a probe that
/// launched one would report the grant of a process nobody chose to run.
struct LocalRustServerPermissionProbe: ServerPermissionProbing {
    private static let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "permissions")
    let connect: @Sendable () async throws -> LocalRustTerminalConnection

    func status(of permission: SystemPermission, requesting: Bool) async -> ServerPermissionAnswer {
        guard permission.isServerRouted else { return .unavailable }
        let connection: LocalRustTerminalConnection
        do { connection = try await connect() }
        catch {
            Self.logger.trace("No server answered a permission status request: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
        defer { connection.disconnect() }
        do {
            return try await connection.permissionStatus(of: permission, requesting: requesting)
        } catch {
            Self.logger.trace("The server's permission reply was unusable: \(error.localizedDescription, privacy: .public)")
            return .unavailable
        }
    }
}

/// Sends restart requests to the running server over its local socket.
struct LocalRustServerRestarter: ServerRestarting {
    let connect: @Sendable () async throws -> LocalRustTerminalConnection
    var refreshRegistration: (@Sendable () throws -> Void)?

    func prepare() async throws {
        guard let refreshRegistration else { return }
        // Launchctl and file work: keep it off the main actor.
        try await Task.detached { try refreshRegistration() }.value
    }

    func move(_ request: ServerMoveRequest) async throws -> ServerMoveAnswer {
        let connection = try await connect()
        defer { connection.disconnect() }
        return try await connection.moveSessions(request)
    }

    func send(_ action: ServerRestartAction, ownerPid: UInt32?) async throws -> ServerRestartAnswer {
        let connection = try await connect()
        defer { connection.disconnect() }
        do {
            return try await connection.restartServer(action: action, ownerPid: ownerPid)
        } catch LocalRustTerminalError.server(let message) {
            // The server answered, so it did not act on the request.
            throw LocalRustTerminalError.server(message)
        } catch LocalRustTerminalError.invalidMessage {
            throw LocalRustTerminalError.invalidMessage
        } catch {
            throw ServerRestartAcknowledgementLost(underlying: error.localizedDescription)
        }
    }
}
#endif
