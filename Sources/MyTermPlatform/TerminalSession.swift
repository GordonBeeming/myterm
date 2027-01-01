import AppKit
import Darwin
import Foundation
import MyTermCore

/// This is the only contract a terminal engine needs to implement, so the rest of the app does
/// not depend on SwiftTerm types.
@MainActor
public protocol TerminalEngine: AnyObject {
    func makeSession(configuration: TerminalSessionConfiguration) throws -> any TerminalProcessSession
}

@MainActor
public protocol TerminalProcessSession: AnyObject {
    var isRunning: Bool { get }
    var isStarting: Bool { get }
    /// Whether the pane is connected to what runs its shell. False while a pane that was connected
    /// is getting back to it.
    var isTransportAttached: Bool { get }
    var survivesApplicationTermination: Bool { get }
    var activeForegroundProcessName: String? { get }
    /// The shell this pane is attached to, where the engine knows it. A shell brought back after a
    /// restart is a different process.
    var shellProcessID: pid_t? { get }
    /// The sign-in of the Claude Code running in this terminal, read from the process. Nil when no
    /// Claude runs here or the engine cannot see its processes.
    var foregroundClaudeConfiguration: ClaudeConfiguration? { get }
    var onEvent: (@MainActor (TerminalSessionEvent) -> Void)? { get set }

    /// Returns the stable native view for this session. Calling this must never create a process.
    func terminalView() -> NSView
    func start() throws
    func resize(columns: Int, rows: Int)
    func focus()
    /// Opens the engine's find bar over the scrollback, if it has one.
    func showFind()
    /// Scrolls the terminal to, and selects, the match of `text` that has `occurrenceFromEnd` later
    /// matches after it (0 is the last match in the buffer). Does nothing when there is no such match,
    /// and while an alternate-screen app is showing: the find would search that screen, while the
    /// text the match was counted in is the normal buffer, so the count would not line up.
    func revealMatch(_ text: String, occurrenceFromEnd: Int)
    func terminate()
    /// Releases the view's attachment while leaving a persistent host running.
    func detach()
    func insertLocalText(_ text: String) throws
    func apply(runtimeConfiguration: TerminalRuntimeConfiguration)
    func contentSnapshot(maximumCharacters: Int) -> String
    /// The scrollback as the engine's find reads it: one line per logical line, with rows that were
    /// soft-wrapped by the terminal's width joined back together. A match counted in this text is
    /// the match the find steps to, which `contentSnapshot`, with a newline at every row, cannot
    /// promise. Engines without a find of their own return `contentSnapshot`.
    func searchableText(maximumCharacters: Int) -> String
    func setContentChangeHandler(_ handler: (@MainActor () -> Void)?)
    func setPaneActive(_ isActive: Bool)
    /// Tells the engine what to run in this pane's folder if its shell is lost and has to be
    /// started again, such as after a restart. Nil clears it. Engines that cannot restart a lost
    /// shell on their own ignore it.
    ///
    /// `rearmID` names the agent run the command belongs to. A run that already finished is not
    /// started again by a repeat of its own ID, and a new ID is a new decision.
    func setRestoreCommand(_ command: String?, directory: URL?, rearmID: String?)
    /// Runs the saved restore command again in a shell that is waiting at its prompt. False when
    /// the terminal cannot take it, in which case nothing is sent.
    func retryRestoreCommand(_ command: String, directory: URL, rearmID: String) -> Bool
}

public extension TerminalProcessSession {
    func setRestoreCommand(_ command: String?, directory: URL?, rearmID: String?) {}
    func retryRestoreCommand(_ command: String, directory: URL, rearmID: String) -> Bool { false }

    func setRestoreCommand(_ command: String?, directory: URL?) {
        setRestoreCommand(command, directory: directory, rearmID: nil)
    }
}

public struct TerminalRemoteOutput: Equatable, Sendable {
    public let generation: UUID
    public let sequence: UInt64
    public let bytes: Data

    public init(generation: UUID, sequence: UInt64, bytes: Data) {
        self.generation = generation
        self.sequence = sequence
        self.bytes = bytes
    }
}

public struct TerminalRemoteCheckpoint: Equatable, Sendable {
    public let generation: UUID
    public let sequence: UInt64
    public let bytes: Data

    public init(generation: UUID, sequence: UInt64, bytes: Data) {
        self.generation = generation
        self.sequence = sequence
        self.bytes = bytes
    }
}

public struct TerminalRemoteGeometry: Equatable, Sendable {
    public let generation: UUID
    public let columns: Int
    public let rows: Int

    public init(generation: UUID, columns: Int, rows: Int) {
        self.generation = generation
        self.columns = columns
        self.rows = rows
    }
}

public enum TerminalRemoteSessionError: Error, Equatable, LocalizedError, Sendable {
    case unavailable
    case inputTemporarilyUnavailable
    case notRunning
    case staleGeneration
    case invalidInput
    case replayGap

    public var errorDescription: String? {
        switch self {
        case .unavailable: "This terminal engine does not support remote sessions."
        case .inputTemporarilyUnavailable: "Terminal input is temporarily unavailable. Wait for the terminal to reconnect or check who controls it."
        case .notRunning: "The terminal process is not running."
        case .staleGeneration: "The terminal session has restarted. Attach again before sending input."
        case .invalidInput: "The terminal input or dimensions are invalid."
        case .replayGap: "The requested terminal output is no longer available. Request a new checkpoint."
        }
    }
}

@MainActor
public protocol TerminalRemoteSession: TerminalProcessSession {
    var remoteGeneration: UUID { get }
    var remoteSequence: UInt64 { get }
    var remoteGeometry: TerminalRemoteGeometry { get }
    func setRemoteCaptureEnabled(_ enabled: Bool)
    func setRemoteOutputHandler(_ handler: (@MainActor (TerminalRemoteOutput) -> Void)?)
    func setRemoteGeometryHandler(_ handler: (@MainActor (TerminalRemoteGeometry) -> Void)?)
    func remoteCheckpoint() throws -> TerminalRemoteCheckpoint
    func remoteReplay(after sequence: UInt64) throws -> [TerminalRemoteOutput]
    func sendRemoteInput(_ bytes: Data, generation: UUID) throws
    func resizeRemotely(columns: Int, rows: Int, generation: UUID) throws
    func pasteRemoteImage(_ payload: RemoteTerminalImagePayload) throws
    func setRemoteControllerActive(_ active: Bool)
    func setRemoteTakeControlHandler(_ handler: (@MainActor () -> Void)?)
    /// The Companion device that controls this terminal, named in its "Sized by" status.
    func setRemoteControllerName(_ name: String?)
}

public extension TerminalProcessSession {
    var isStarting: Bool { false }
    var isTransportAttached: Bool { true }
    var survivesApplicationTermination: Bool { false }
    var activeForegroundProcessName: String? { nil }
    var foregroundClaudeConfiguration: ClaudeConfiguration? { nil }
    var shellProcessID: pid_t? { nil }

    func showFind() {}

    func revealMatch(_ text: String, occurrenceFromEnd: Int) {}

    func apply(runtimeConfiguration: TerminalRuntimeConfiguration) {}

    func contentSnapshot(maximumCharacters: Int) -> String { "" }

    func searchableText(maximumCharacters: Int) -> String { contentSnapshot(maximumCharacters: maximumCharacters) }

    func setContentChangeHandler(_ handler: (@MainActor () -> Void)?) {}

    func setPaneActive(_ isActive: Bool) {}

    func detach() { terminate() }

    func insertLocalText(_ text: String) throws { throw TerminalRemoteSessionError.unavailable }
}

public struct TerminalColor: Equatable, Sendable {
    public let red: UInt16
    public let green: UInt16
    public let blue: UInt16

    public init(red: UInt16, green: UInt16, blue: UInt16) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

public enum TerminalCursorShape: Equatable, Sendable {
    case block
    case underline
    case bar
}

public struct TerminalCursorConfiguration: Equatable, Sendable {
    public let shape: TerminalCursorShape
    public let blinks: Bool

    public init(shape: TerminalCursorShape = .block, blinks: Bool = true) {
        self.shape = shape
        self.blinks = blinks
    }
}

public struct TerminalAppearance: Equatable, Sendable {
    public let foreground: TerminalColor?
    public let background: TerminalColor?
    public let cursor: TerminalCursorConfiguration

    public init(
        foreground: TerminalColor? = nil,
        background: TerminalColor? = nil,
        cursor: TerminalCursorConfiguration = TerminalCursorConfiguration()
    ) {
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
    }
}

public struct TerminalRuntimeConfiguration: Equatable, Sendable {
    public let fontName: String?
    public let fontSize: Double
    public let appearance: TerminalAppearance
    public let scrollbackLines: Int
    public let optionAsMeta: Bool
    public let emacsWordSelectionEnabled: Bool
    public let gpuRendering: Bool

    public init(
        fontName: String? = nil,
        fontSize: Double = 13,
        appearance: TerminalAppearance = TerminalAppearance(),
        scrollbackLines: Int = 5_000,
        optionAsMeta: Bool = true,
        emacsWordSelectionEnabled: Bool = true,
        gpuRendering: Bool = false
    ) {
        self.fontName = fontName
        self.fontSize = max(fontSize, 1)
        self.appearance = appearance
        self.scrollbackLines = max(scrollbackLines, 0)
        self.optionAsMeta = optionAsMeta
        self.emacsWordSelectionEnabled = emacsWordSelectionEnabled
        self.gpuRendering = gpuRendering
    }
}

public struct TerminalSessionConfiguration: Equatable, Sendable {
    public let shell: URL
    public let workingDirectory: URL
    public let shellArguments: [String]
    public let initialCommand: String?
    public let environment: [String: String]
    public let runtimeConfiguration: TerminalRuntimeConfiguration
    public let restoredOutput: String?
    public let continuityIdentifier: UUID?
    public let continuityDirectory: URL?
    public let continuityHelperURL: URL?

    public init(
        shell: URL = TerminalSessionConfiguration.loginShellURL(),
        workingDirectory: URL,
        shellArguments: [String] = ["-l"],
        initialCommand: String? = nil,
        environment: [String: String] = [:],
        runtimeConfiguration: TerminalRuntimeConfiguration = TerminalRuntimeConfiguration(),
        restoredOutput: String? = nil,
        continuityIdentifier: UUID? = nil,
        continuityDirectory: URL? = nil,
        continuityHelperURL: URL? = nil
    ) {
        self.shell = shell
        self.workingDirectory = workingDirectory.standardizedFileURL
        self.shellArguments = shellArguments
        self.initialCommand = initialCommand
        self.environment = environment
        self.runtimeConfiguration = runtimeConfiguration
        self.restoredOutput = restoredOutput
        self.continuityIdentifier = continuityIdentifier
        self.continuityDirectory = continuityDirectory
        self.continuityHelperURL = continuityHelperURL
    }

    /// The same terminal, started again after its shell was lost: only the agent's own resume
    /// command runs, so a startup command the user configured is not repeated.
    public func restarting(running command: String?, in directory: URL?) -> TerminalSessionConfiguration {
        TerminalSessionConfiguration(
            shell: shell,
            workingDirectory: directory ?? workingDirectory,
            shellArguments: shellArguments,
            initialCommand: command,
            environment: environment,
            runtimeConfiguration: runtimeConfiguration,
            restoredOutput: restoredOutput,
            continuityIdentifier: continuityIdentifier,
            continuityDirectory: continuityDirectory,
            continuityHelperURL: continuityHelperURL
        )
    }

    public static func loginShellURL() -> URL {
        if let account = getpwuid(getuid()), account.pointee.pw_shell.pointee != 0 {
            return URL(fileURLWithPath: String(cString: account.pointee.pw_shell))
        }
        return URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
    }
}

public enum TerminalSessionEvent: Equatable, Sendable {
    case titleChanged(String)
    case agentActivity(AgentActivityReport)
    /// An attachment snapshot restores state; it is not a newly occurring agent event.
    case restoredAgentActivity(AgentActivityReport)
    /// A program in the pane reported its status through OSC 7501.
    case programStatus(ProgramStatusReport)
    case workingDirectoryChanged(URL)
    case openURL(URL)
    /// A file clicked in a terminal of another server, as written there, and the folder it is in.
    case openRemotePath(String, directory: String?)
    /// What another server's session list says its agent is doing. It names no conversation.
    case serverAgentStatus(AgentActivityReport, isRestoration: Bool)
    case processTerminated(exitCode: Int32?)
    case failed(TerminalSessionFailure)
    /// A startup command could not be sent, but the terminal process is still usable.
    case initialCommandFailed(TerminalSessionFailure)
    /// The server declined this run and the app verified that its fallback did not submit the command.
    case fallbackResumeDispatchFailed(command: String, rearmID: String?, failure: TerminalSessionFailure)
    case runtimeOperationFailed(TerminalSessionFailure)
    /// A shell that missed the readiness grace period became ready, and its startup command was
    /// sent. Any notice that said the command was still waiting no longer applies.
    case initialCommandSentAfterDelay
    case runtimeNotice(String)
    case idleShellStarted
    /// The shell has returned to a prompt after this locally observed input.
    case shellPromptReady(inputRevision: UInt64)
    case shellCommandStarted
    /// A server-owned terminal is attached and available for companion observation.
    case transportAttached
    case transportInterrupted(String)
    /// The process in front of the pane's shell changed. `nil` means the shell has the pane
    /// back, which is the one thing an agent killed without its own hook cannot report.
    case foregroundProcessChanged(String?)
}

public enum TerminalLinkRouter {
    public static func url(
        from link: String,
        clickedRowText: String? = nil,
        workingDirectory: URL? = nil
    ) -> URL? {
        url(
            from: link,
            clickedRowText: clickedRowText,
            workingDirectory: workingDirectory,
            pathExists: pathExists(atPath:)
        )
    }

    static func url(
        from link: String,
        clickedRowText: String?,
        workingDirectory: URL? = nil,
        pathExists: (String) -> Bool
    ) -> URL? {
        var candidate = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        if let clickedPath = disambiguatedAbsolutePath(
            from: candidate,
            clickedRowText: clickedRowText,
            pathExists: pathExists
        ) {
            candidate = clickedPath
        }

        if candidate.hasPrefix("/") {
            let url = URL(fileURLWithPath: candidate).standardizedFileURL
            return pathExists(url.path) ? url : nil
        }

        if candidate.lowercased().hasPrefix("file:") {
            guard let url = URL(string: candidate), url.isFileURL, !url.path.isEmpty else {
                return nil
            }
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return nil
            }
            components.path = URL(fileURLWithPath: url.path).standardizedFileURL.path
            guard pathExists(components.path) else { return nil }
            return components.url
        }

        if let webURL = webURL(from: candidate) {
            return webURL
        }

        guard URLComponents(string: candidate)?.scheme == nil,
              let workingDirectory,
              workingDirectory.isFileURL else {
            return nil
        }
        let directory = URL(fileURLWithPath: workingDirectory.path, isDirectory: true)
        let url = URL(fileURLWithPath: candidate, relativeTo: directory).standardizedFileURL
        return pathExists(url.path) ? url : nil
    }

    private static func disambiguatedAbsolutePath(
        from candidate: String,
        clickedRowText: String?,
        pathExists: (String) -> Bool
    ) -> String? {
        guard candidate.hasPrefix("/"),
              let clickedRowText,
              let rootStart = clickedRowText.firstIndex(of: "/")
        else {
            return nil
        }

        let clickedPath = clickedRowText[rootStart...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let joinsAnotherAbsolutePath = candidate.hasSuffix(clickedPath)
            || candidate.hasPrefix("\(clickedPath)-/")
        guard candidate != clickedPath,
              !pathExists(candidate),
              joinsAnotherAbsolutePath,
              pathExists(clickedPath) else {
            return nil
        }
        return clickedPath
    }

    private static func pathExists(atPath path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    public enum RemoteTarget: Equatable, Sendable {
        case web(URL)
        case path(String)
    }

    /// What a link in another server's terminal points at. Its files cannot be looked up here, so
    /// anything without a scheme is a path there. Nil for other schemes, which this Mac opens.
    public static func remoteTarget(from link: String) -> RemoteTarget? {
        let candidate = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }
        if let url = webURL(from: candidate) { return .web(url) }
        if candidate.lowercased().hasPrefix("file:") {
            guard let url = URL(string: candidate), url.isFileURL, !url.path.isEmpty else { return nil }
            return .path(url.path)
        }
        return externalURL(from: candidate) == nil ? .path(candidate) : nil
    }

    public static func webURL(from link: String) -> URL? {
        guard let url = URL(string: link),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil
        else {
            return nil
        }
        return url
    }

    static func externalURL(from link: String) -> URL? {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              !scheme.isEmpty,
              !["file", "http", "https"].contains(scheme) else {
            return nil
        }
        return url
    }
}

public struct TerminalSessionFailure: LocalizedError, Equatable, Sendable {
    public let message: String
    public var errorDescription: String? { message }

    public init(message: String) {
        self.message = message
    }
}

public enum TerminalWorkingDirectoryNormalizer {
    public static func normalize(_ directory: String?) -> URL? {
        guard let directory else { return nil }
        let candidate = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return nil }

        if let components = URLComponents(string: candidate), let scheme = components.scheme {
            guard scheme.caseInsensitiveCompare("file") == .orderedSame,
                  let fileURL = components.url,
                  fileURL.isFileURL
            else {
                return nil
            }
            return URL(fileURLWithPath: fileURL.path).standardizedFileURL
        }

        return URL(fileURLWithPath: candidate).standardizedFileURL
    }
}
