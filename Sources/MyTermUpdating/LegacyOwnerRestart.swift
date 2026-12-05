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
    /// Verifies the release that will retire `owner` and checks it can, without stopping anything.
    /// Done before the final readiness check, so a slow verification cannot let the world change
    /// between that check and the stop.
    func prepareRetirement(of owner: LegacyOwner) async throws -> LegacyRetirement
}

/// A verified command that stops one named owner. Running it is the only step that does.
public struct LegacyRetirement: Sendable {
    public let execute: @Sendable () async throws -> Void

    public init(execute: @escaping @Sendable () async throws -> Void) { self.execute = execute }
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

    func prepareRetirement(of owner: LegacyOwner) async throws -> LegacyRetirement {
        let executable = try await Task.detached { try prepare() }.value
        let socket = publicSocket
        let run = run
        return LegacyRetirement {
            try await Task.detached {
                try run(executable, ["retire-owner", socket.path, "--pid", String(owner.pid),
                                     "--started", String(owner.startSeconds)])
            }.value
        }
    }

    /// An older release has no such command, and running one it lacks would fail after the app had
    /// already waited for the agents. Anything but exactly the capability counts as unsupported.
    static func requireRetireCapability(in output: String) throws {
        guard output.trimmingCharacters(in: .whitespacesAndNewlines) == retireCapability else {
            throw MacServerError(unsupportedRelease)
        }
    }
}
