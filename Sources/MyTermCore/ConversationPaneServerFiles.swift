import Foundation

/// The files beside the MyTerm server's socket that turn conversations on and configure them.
public struct ConversationServerFiles: Equatable, Sendable {
    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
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
        guard isPresent else {
            do { try FileManager.default.removeItem(at: marker) } catch CocoaError.fileNoSuchFile {}
            return
        }
        try prepare(directory)
        try Data().write(to: marker, options: .atomic)
    }

    public var isEnabled: Bool { FileManager.default.fileExists(atPath: marker.path) }

    public func enable() throws {
        try prepare(directory)
        try Data().write(to: marker, options: .atomic)
    }

    public func disable() throws {
        do { try FileManager.default.removeItem(at: marker) } catch CocoaError.fileNoSuchFile {}
    }

    /// An empty path removes the setting, so the host runs no script.
    public func writeSetupScript(_ path: String) throws {
        guard let absolute = try Self.absoluteSetupScript(path) else {
            do { try FileManager.default.removeItem(at: setupScript) } catch CocoaError.fileNoSuchFile {}
            return
        }
        try prepare(directory)
        try Data((absolute + "\n").utf8).write(to: setupScript, options: .atomic)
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
