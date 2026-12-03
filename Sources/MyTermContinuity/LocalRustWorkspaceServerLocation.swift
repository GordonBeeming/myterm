import CryptoKit
import Foundation
import Darwin

/// The bundled server keeps the socket and launchd label used by existing saved selections.
public struct LocalRustWorkspaceServerLocation: Sendable {
    public static let executableName = "myterm-server"
    public static let previousExecutableName = "myterm-local-terminal"
    public static let previousDesktopExecutableName = "MyTerm Terminal Server"

    public static func isServerExecutableName(_ name: String) -> Bool {
        name == executableName || name == previousExecutableName
    }

    public let namespace: URL
    public let runtime: URL
    public let label: String

    public init(namespace: URL, appIdentifier: String, handoff: Bool = true) {
        self.namespace = namespace.resolvingSymlinksInPath()
        let profile = self.namespace.path
        let scope = handoff ? "handoff-v1:\(profile)" : profile
        let hash = SHA256.hash(data: Data(scope.utf8)).prefix(12)
            .map { String(format: "%02x", $0) }.joined()
        label = "\(appIdentifier).local-terminal.\(hash)"
        runtime = URL(fileURLWithPath: "/private/tmp/myterm-rust-\(getuid())-\(hash)", isDirectory: true)
    }

    public static let socketName = "terminal.sock"

    public static func ownerSocket(for frontend: URL) -> URL { privateSocket(".o.", for: frontend) }

    public static func preflightSocket(for frontend: URL) -> URL { privateSocket(".p.", for: frontend) }

    // The Rust owner uses the first eight SHA-256 bytes of the public socket basename.
    private static func privateSocket(_ prefix: String, for frontend: URL) -> URL {
        let hash = SHA256.hash(data: Data(frontend.lastPathComponent.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        return frontend.deletingLastPathComponent().appendingPathComponent(prefix + hash)
    }

    public var activationDirectory: URL { namespace.appendingPathComponent("server-activation") }

    /// Where the server keeps the launch settings of its panes. It sits with the profile, which
    /// survives a restart, and the server creates it private to the account.
    public var restoreDirectory: URL { namespace.appendingPathComponent("restore-state", isDirectory: true) }

    /// Startup and reconnect recovery share this lock with the bundled updater.
    public func reserveFrontendRegistration(waiting: TimeInterval = 0) throws -> Int32 {
        try SessionHostSocket.prepareDirectory(runtime)
        let descriptor = open(runtime.appendingPathComponent(".update.lock").path,
                              O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SessionHostError.system("open frontend registration lock", errno) }
        var info = stat()
        do {
            guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
                  info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
                throw SessionHostError.insecureDirectory
            }
            let deadline = ProcessInfo.processInfo.systemUptime + waiting
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                let error = errno
                guard error == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < deadline else {
                    throw SessionHostError.system("reserve frontend registration", error)
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
            return descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }
}
