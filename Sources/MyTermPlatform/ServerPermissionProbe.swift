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
#endif
