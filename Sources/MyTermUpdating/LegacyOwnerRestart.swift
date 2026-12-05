import Foundation

/// A session owner the app found running, identified by pid and start time so a pid that was
/// reused is never mistaken for it.
public struct LegacyOwner: Equatable, Sendable {
    public let pid: UInt32
    /// Unix seconds, as the process table reports them.
    public let startSeconds: UInt64

    public init(pid: UInt32, startSeconds: UInt64) {
        self.pid = pid
        self.startSeconds = startSeconds
    }
}

/// Restarts a session owner that predates server-driven restarts. Such an owner cannot be asked to
/// restart, and keeps the launchd limits it started with, so the app has to retire it and let the
/// server bring a new one up.
public protocol LegacyOwnerRestarting: Sendable {
    /// The live session owner, or nil when none is running.
    func owner() async throws -> LegacyOwner?
    /// Stops `owner` and leaves the next start to bring a new one up. The owner names the process
    /// that was waited on, so a different one is never retired in its place.
    func retire(_ owner: LegacyOwner) async throws
}

/// Retires the owner through the selected release's own `retire-owner` command: the old payload
/// running the owner does not have it.
struct BundledLegacyOwner: LegacyOwnerRestarting {
    static let retireCapability = "owner-retire-v1"
    static let unsupportedRelease = "The installed server release can't restart this older server. Check for a server update, then try again."

    let observe: @Sendable () throws -> LegacyOwner?
    /// Returns the selected release's executable once it is verified and known to have the command.
    let prepare: @Sendable () throws -> URL
    let publicSocket: URL
    let run: @Sendable (URL, [String]) throws -> Void

    func owner() async throws -> LegacyOwner? {
        try await Task.detached { try observe() }.value
    }

    func retire(_ owner: LegacyOwner) async throws {
        try await Task.detached {
            let executable = try prepare()
            try run(executable, ["retire-owner", publicSocket.path, "--pid", String(owner.pid),
                                 "--started", String(owner.startSeconds)])
        }.value
    }

    /// An older release has no such command, and running one it lacks would fail after the app had
    /// already waited for the agents. Anything but exactly the capability counts as unsupported.
    static func requireRetireCapability(in output: String) throws {
        guard output.trimmingCharacters(in: .whitespacesAndNewlines) == retireCapability else {
            throw MacServerError(unsupportedRelease)
        }
    }
}
