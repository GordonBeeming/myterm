import Foundation

/// The files beside the MyTerm server's socket that turn conversations on and configure them.
public struct ConversationServerFiles: Equatable, Sendable {
    public let directory: URL
    /// A copy of the switches that outlives a restart. The socket's folder is emptied at boot, and
    /// a server that starts at login copies from here what is missing. Only this side writes it.
    public let durableDirectory: URL?

    public init(directory: URL, durableDirectory: URL? = nil) {
        self.directory = directory
        self.durableDirectory = durableDirectory
    }

    /// The folder beside the server's saved panes, where the server looks for the copy.
    public static func durableDirectory(besideRestoreDirectory restore: URL) -> URL {
        restore.deletingLastPathComponent().appendingPathComponent("conversation-switches", isDirectory: true)
    }

    public var hostSocket: URL { directory.appendingPathComponent("conversation-host.sock") }
    /// The running server starts the conversation host when this appears.
    public var marker: URL { directory.appendingPathComponent("conversations.enabled") }
    public var setupScript: URL { directory.appendingPathComponent("conversations.setup-script") }

    /// While this exists the server accepts conversations with full access. It reads it at each use.
    public var fullAccess: URL { directory.appendingPathComponent("conversations.full-access") }

    /// While this exists full access also accepts what the person's hooks and rules ask about.
    public var approveAll: URL { directory.appendingPathComponent("conversations.approve-all") }

    public func setFullAccess(_ isAllowed: Bool, approvesAll: Bool) throws {
        try set(approveAll, isAllowed && approvesAll)
        try set(fullAccess, isAllowed)
    }

    private func set(_ marker: URL, _ isPresent: Bool) throws {
        try store(isPresent ? Data() : nil, at: marker)
    }

    /// Writes or removes a switch in both places. A removal takes the durable copy first, so a
    /// crash part way can never bring a switch back at the next boot.
    private func store(_ contents: Data?, at file: URL) throws {
        let durable = durableDirectory?.appendingPathComponent(file.lastPathComponent)
        guard let contents else {
            for url in [durable, file].compactMap({ $0 }) {
                do { try FileManager.default.removeItem(at: url) } catch CocoaError.fileNoSuchFile {}
            }
            return
        }
        for url in [durable, file].compactMap({ $0 }) {
            try prepare(url.deletingLastPathComponent())
            try contents.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public var isEnabled: Bool { FileManager.default.fileExists(atPath: marker.path) }

    public func enable() throws {
        try store(Data(), at: marker)
    }

    public func disable() throws {
        try store(nil, at: marker)
    }

    /// The person's explicit "off". Without it the setting has only never been chosen, and joining
    /// an account turns conversations on.
    private var turnedOff: URL? { durableDirectory?.appendingPathComponent("conversations.disabled") }

    /// Only for the person's own choice. Enabling for saved panes leaves the record alone.
    public func recordTurnedOff(_ isOff: Bool) throws {
        guard let turnedOff else { return }
        guard isOff else {
            do { try FileManager.default.removeItem(at: turnedOff) } catch CocoaError.fileNoSuchFile {}
            return
        }
        try prepare(turnedOff.deletingLastPathComponent())
        try Data().write(to: turnedOff, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: turnedOff.path)
    }

    /// Stops the next boot turning conversations back on for a profile that turned them off and no
    /// longer wants them. The running server keeps its own switch until the restart that empties
    /// its folder. One never turned off is left as it is, or joining an account would be undone.
    public func forgetDurableEnablement() throws {
        guard let durableDirectory, let turnedOff,
              FileManager.default.fileExists(atPath: turnedOff.path) else { return }
        for file in [marker, setupScript] {
            do {
                try FileManager.default.removeItem(at: durableDirectory.appendingPathComponent(file.lastPathComponent))
            } catch CocoaError.fileNoSuchFile {}
        }
    }

    /// An empty path removes the setting, so the host runs no script.
    public func writeSetupScript(_ path: String) throws {
        guard let absolute = try Self.absoluteSetupScript(path) else {
            try store(nil, at: setupScript)
            return
        }
        try store(Data((absolute + "\n").utf8), at: setupScript)
    }

    /// The path as the host reads it: nil for none. The host has no folder to resolve a relative
    /// path against, so one is refused rather than left to run something else or nothing.
    public static func absoluteSetupScript(_ path: String) throws -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/"), !expanded.contains(where: \.isNewline) else {
            throw ConversationSetupScriptError.notAbsolute(trimmed)
        }
        return expanded
    }

    /// What stops this Mac running the script, or nil. It does not refuse the value: the script may
    /// live on another machine. A relative path is refused when saving, so it is not judged here.
    public static func setupScriptProblem(_ path: String) -> ConversationSetupScriptProblem? {
        let absolute: String?
        do { absolute = try absoluteSetupScript(path) } catch { return nil }
        guard let absolute else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: absolute, isDirectory: &isDirectory) else {
            return .missing(absolute)
        }
        if isDirectory.boolValue { return .folder(absolute) }
        return FileManager.default.isExecutableFile(atPath: absolute) ? nil : .notExecutable(absolute)
    }

    /// The server refuses a socket directory other accounts can read.
    private func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
}

public enum ConversationSetupScriptProblem: Equatable, Sendable {
    case missing(String), folder(String), notExecutable(String)

    public var message: String {
        switch self {
        case .missing(let path): "No file at \(path)"
        case .folder(let path): "\(path) is a folder"
        case .notExecutable(let path): "\(path) is not executable: run chmod +x on it"
        }
    }
}

public enum ConversationSetupScriptError: LocalizedError, Equatable {
    case notAbsolute(String)

    public var errorDescription: String? {
        switch self {
        case .notAbsolute(let path):
            "The session setup script needs a full path, such as /Users/you/setup.sh or ~/setup.sh: \(path)"
        }
    }
}
