import AppKit
import Darwin
import Foundation
import MyTermCore
import MyTermContinuity
import OSLog
@preconcurrency import SwiftTerm
import UniformTypeIdentifiers

private enum ShellActivity: String {
    case prompt, busy
}

@MainActor
public final class SwiftTermTerminalEngine: TerminalEngine {
    public init() {}

    public func makeSession(configuration: TerminalSessionConfiguration) throws -> any TerminalProcessSession {
        try SwiftTermTerminalSession(configuration: configuration)
    }
}

@MainActor
public final class SwiftTermTerminalSession: NSObject, TerminalProcessSession, TerminalRemoteSession {
    public private(set) var isRunning = false
    public var isStarting: Bool { persistentStartTask != nil }
    public var isTransportAttached: Bool {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil { return rustConnection != nil }
        #endif
        return true
    }
    public var survivesApplicationTermination: Bool {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil { return isRunning && rustShellPID != nil }
        #endif
        return persistentConnection != nil && isRunning
    }
    public var onEvent: (@MainActor (TerminalSessionEvent) -> Void)?

    public var activeForegroundProcessName: String? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            // Always asked live: close confirmation, quit cleanup and agent recovery act on this, and
            // a command started since the last poll must count. The poll is for status only.
            return rustForegroundProcess()?.name
        }
        #endif
        if persistentConnection != nil {
            // The app no longer owns the PTY. The foreground process group is reported by
            // the host rather than guessed from the helper's or shell's process name.
            return persistentForegroundProcessName
        }
        guard isRunning,
              terminal.process.childfd >= 0,
              terminal.process.shellPid > 0 else { return nil }
        let foregroundProcessGroup = tcgetpgrp(terminal.process.childfd)
        let shellProcessGroup = getpgid(terminal.process.shellPid)
        guard foregroundProcessGroup > 0,
              shellProcessGroup > 0,
              foregroundProcessGroup != shellProcessGroup else { return nil }

        return Self.processGroupName(foregroundProcessGroup)
    }

    private nonisolated static func processGroupName(_ foregroundProcessGroup: pid_t) -> String {
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let length = name.withUnsafeMutableBytes { buffer in
            proc_name(foregroundProcessGroup, buffer.baseAddress, UInt32(buffer.count))
        }
        guard length > 0 else { return "Unknown foreground process" }
        return String(
            decoding: name.prefix(Int(length)).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    private func rustForegroundProcess() -> (name: String, pid: pid_t)? {
        guard isRunning, let shellPID = rustShellPID else { return nil }
        return Self.rustForegroundProcess(shellPID: shellPID)
    }

    /// Pure syscalls, so the poll can run it off the main thread.
    private nonisolated static func rustForegroundProcess(shellPID: pid_t) -> (name: String, pid: pid_t)? {
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(shellPID, PROC_PIDTBSDINFO, 0, &info, expected) == expected,
              let foreground = pid_t(exactly: info.e_tpgid), foreground > 0,
              foreground != getpgid(shellPID) else { return nil }
        return rustForegroundProcess(group: foreground)
    }

    /// A shell wrapper can lead the foreground group while its agent child owns the input.
    private nonisolated static func rustForegroundProcess(group: pid_t) -> (name: String, pid: pid_t) {
        let leader = processGroupName(group)
        if isVersionedClaude(name: leader, pid: group) { return ("claude", group) }
        guard ["sh", "bash", "zsh", "fish"].contains(leader) else { return (leader, group) }

        let stride = MemoryLayout<pid_t>.stride
        var members = [pid_t](repeating: 0, count: 64)
        let written = members.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), $0.baseAddress, Int32($0.count))
        }
        guard written > 0, Int(written) < members.count * stride else { return (leader, group) }
        for pid in members.prefix(Int(written) / stride) where pid > 0 && pid != group && getpgid(pid) == group {
            let name = processGroupName(pid)
            if CodexLauncher(rawValue: name) != nil { return (name, pid) }
            if name == "claude" || isVersionedClaude(name: name, pid: pid) { return ("claude", pid) }
        }
        return (leader, group)
    }

    private nonisolated static func isVersionedClaude(name: String, pid: pid_t) -> Bool {
        name.first?.isNumber == true && name.contains(".")
            && ClaudeProcessConfiguration.isClaudeProcess(pid, named: name)
    }
    #endif

    public var foregroundClaudeConfiguration: ClaudeConfiguration? {
        guard isRunning else { return nil }
        let shell = attachedShellPID ?? terminal.process.shellPid
        return ClaudeProcessConfiguration.configuration(belowShell: shell)
    }

    public var foregroundClaudeConversation: AgentSessionHandle? {
        guard isRunning, activeForegroundProcessName != nil else { return nil }
        return ClaudeProcessConfiguration.conversation(belowShell: attachedShellPID ?? terminal.process.shellPid)
    }

    // A lost shell is restarted with its own resume command instead of the saved startup command,
    // so the configuration changes once that happens.
    private var configuration: TerminalSessionConfiguration
    private var restoreCommand: String?
    private var restoreDirectory: URL?
    /// One automatic fresh attach per loss, so a server that keeps failing cannot loop the pane.
    private var automaticReattachAttempted = false
    private var startedServerForLostShell = false
    /// The resume for a shell this app just replaced. The server runs it, with its network wait and
    /// retries, once the replacement is attached.
    private var deferredRestoreRun: String?
    /// The app-side fallback for a server that cannot run the resume. It waits for the shell to
    /// announce its prompt, like any startup command, and is dropped if that integration fails.
    private var fallbackResume = DeferredResume()
    private var restoreRevision: UInt64 = 0
    private var restoreRearmID: String?
    private var restorePublishTask: Task<Void, Never>?
    private var runtimeConfiguration: TerminalRuntimeConfiguration
    private let terminal: MyTermLocalProcessTerminalView
    private var persistentConnection: PersistentTerminalConnection?
    #if DEBUG || MYTERM_RUST_WORKSPACES
    private typealias RustWorkspace = (backend: LocalRustWorkspaceBackend, paneID: UUID)
    private var rustWorkspace: RustWorkspace?
    private var migratedLegacyWorkspace: RustWorkspace?
    private enum RustStartup { case restore, reattach, replace }
    private var rustStartupRetry: RustStartup?
    public private(set) var rustRecovery: LocalRustWorkspaceRecovery?
    /// Waits for the server to answer again after an attach failed because it was not there, then
    /// reattaches. At most one per pane, and every other start of the pane cancels it first.
    private var autoReattachTask: ReattachWait?
    /// Ends the wait when the pane is released without a detach or terminate, so a forgotten pane
    /// does not keep a probe running against the server.
    private final class ReattachWait {
        let task: Task<Void, Never>
        init(_ task: Task<Void, Never>) { self.task = task }
        deinit { task.cancel() }
    }
    /// A launch that failed before anything reached the server. Reattaching would find no such
    /// shell and replace it without the startup command, so the launch itself is repeated.
    private struct LaunchAwaitingServer {
        let selection: LocalRustWorkspaceBackend.Selection
        let launch: LocalRustTerminalConnection.WorkspaceLaunch
        let startupFailure: TerminalSessionFailure?
        let runInitialCommand: Bool
    }
    private var launchAwaitingServer: LaunchAwaitingServer?
    /// The wait a close interrupted, and the saved shell it was for.
    private var suspendedWait: (selection: LocalRustWorkspaceBackend.Selection, toleratingMissingServer: Bool)? {
        didSet { rustRecovery?.isHeldByClose = suspendedWait != nil }
    }
    private var waitToleratesMissingServer = false
    /// Whether the current new shell's launch has been written to a server. Once it has, the shell
    /// may exist whatever happens to the reply, so only attaches follow. It is set for the whole
    /// operation, not per attempt, and so survives the move into the shared wait.
    private var launchSubmitted = false
    /// Panes woken by the same probe would otherwise all attach in the same instant.
    var maximumReattachJitter: Duration = .milliseconds(250)
    private var lastAutomaticReattach: ContinuousClock.Instant?
    /// How long a pane keeps retrying in place before it falls back to waiting for the server.
    var rustAttachmentWindows: (resuming: Duration, other: Duration) = (.seconds(30), .seconds(8))
    /// The least time between two automatic reattaches, so a server that answers but cannot yet
    /// serve the pane is not retried in a tight loop. It doubles with each consecutive automatic
    /// reattach, up to the maximum, and starts over once the pane attaches or the person acts.
    var automaticReattachInterval: Duration = .seconds(1)
    var maximumAutomaticReattachInterval: Duration = .seconds(30)
    private var consecutiveAutomaticReattaches = 0
    private var reattachGapSleep: Task<Void, Error>?
    private var rustConnection: LocalRustTerminalConnection?
    private var rustShellPID: pid_t?
    private var rustController: LocalRustTerminalConnection.Controller?
    private var rustSelection: LocalRustWorkspaceBackend.Selection?
    private var rustAppliedSequence: UInt64?
    private var deferredRustStartupToken: String?
    private var rustReadTask: Task<Void, Never>?
    private var rustCheckpointAttached = false
    private var rustInputDeliveryUncertain = false
    /// A restart drops every connection and the pane is back within moments, with its input intact
    /// in practice. The notice is for a gap long enough that the person may have noticed it.
    var reconnectNoticeGrace: Duration = RustReconnectGap.defaultGrace
    private var rustReconnectGap = RustReconnectGap()
    /// The shell the doubtful input was typed into.
    private var rustUncertainShellPID: pid_t?
    private struct RustGeometry: Equatable {
        let columns: Int
        let rows: Int
        let cellPixels: LocalRustTerminalConnection.CellPixels?
    }
    private var rustRequestedGeometry: RustGeometry?
    /// True only while a live event is applied. Output replayed on attach can hold a probe that
    /// was already answered, and a second answer would reach the program as typed input.
    private var rustAppliesLiveEvent = false
    private var rustMaySendInput: Bool {
        rustConnection != nil && rustController?.ownerConnected == true && rustController?.owner == rustSelection?.clientID
    }
    #endif
    public var shellProcessID: pid_t? { attachedShellPID }

    private var attachedShellPID: pid_t? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if let rustShellPID { return rustShellPID }
        #endif
        return persistentConnection?.attachment.pid
    }
    private var hostSequence: UInt64 = 0
    private struct RequestedHostGeometry: Equatable { let columns: Int; let rows: Int }
    private var requestedHostGeometry: RequestedHostGeometry?
    private var requestedImageGeometry: SessionHostImageGeometry?
    private var persistentStartTask: Task<Void, Never>?
    private enum PendingStartDisposition { case attach, stop, detach }
    private var pendingStartDisposition = PendingStartDisposition.attach
    private var persistentForegroundProcessName: String?
    private var remoteControllerActive = false
    private var legacyMigrationInputFenced = false
    public private(set) var terminalInputRevision: UInt64 = 0
    public private(set) var lastTerminalSubmission: (revision: UInt64, time: Double)?
    private var reportedGeometryLimit = false
    private var workingDirectoryPoller: ProcessWorkingDirectoryPoller?
    private var lastReportedWorkingDirectory: URL?
    private var foregroundProcessTimer: Timer?
    private var foregroundProcessPoller: ForegroundProcessPoller<pid_t>?
    private var lastReportedForegroundProcessName: String?
    private var lastReportedForegroundProcessID: pid_t?
    private var didTerminate = false
    private var startupToken: String?
    private var startupReadinessTimer: Timer?
    /// How long a new shell has to signal readiness before the pane says it is still waiting.
    /// The saved command is still sent when the shell does become ready.
    var startupReadinessGracePeriod: TimeInterval = 10
    private var startupCommandOverdue = false
    private var contentChangeHandler: (@MainActor () -> Void)?
    public private(set) var remoteGeneration = UUID()
    public private(set) var remoteSequence: UInt64 = 0
    private var remoteOutputHandler: (@MainActor (TerminalRemoteOutput) -> Void)?
    private var remoteGeometryHandler: (@MainActor (TerminalRemoteGeometry) -> Void)?
    public private(set) var remoteGeometry: TerminalRemoteGeometry
    private var remoteReplayBuffer: [TerminalRemoteOutput] = []
    private var remoteReplayHead = 0
    private var remoteReplayBytes = 0
    private var remoteCaptureEnabled = false
    private var remoteTakeControlHandler: (@MainActor () -> Void)?
    /// The name of the Companion device that controls this terminal, for its status.
    private var remoteControllerName: String?
    #if DEBUG || MYTERM_RUST_WORKSPACES
    /// Take control automatically: keys typed while this Mac asks the session owner for control.
    private var heldRustKeys = HeldInput<NSEvent>()
    #endif
    private static let maximumRemoteReplayBytes = 4 * 1_024 * 1_024
    private static let maximumRemoteReplayFrames = 4_096
    private static let maximumRemoteInputBytes = 1_024 * 1_024

    public init(configuration: TerminalSessionConfiguration) throws {
        guard configuration.shell.isFileURL,
              FileManager.default.isExecutableFile(atPath: configuration.shell.path)
        else {
            throw TerminalSessionFailure(message: "The configured login shell is not executable: \(configuration.shell.path)")
        }

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: configuration.workingDirectory.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue
        else {
            throw TerminalSessionFailure(message: "The requested working directory does not exist: \(configuration.workingDirectory.path)")
        }

        self.configuration = configuration
        runtimeConfiguration = configuration.runtimeConfiguration
        lastReportedWorkingDirectory = configuration.workingDirectory
        terminal = MyTermLocalProcessTerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480)
        )
        remoteGeometry = TerminalRemoteGeometry(
            generation: remoteGeneration,
            columns: terminal.getTerminal().cols,
            rows: terminal.getTerminal().rows
        )
        super.init()

        terminal.currentWorkingDirectory = configuration.workingDirectory
        terminal.processDelegate = self
        terminal.onOpenWebURL = { [weak self] url in
            Task { @MainActor [weak self] in
                self?.onEvent?(.openURL(url))
            }
        }
        terminal.onContentChanged = { [weak self] in
            self?.contentChangeHandler?()
        }
        terminal.onAgentActivity = { [weak self] report in
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if DEBUG || MYTERM_RUST_WORKSPACES
                if self.rustWorkspace != nil, !self.isRunning { return }
                #endif
                self.onEvent?(.agentActivity(report))
            }
        }
        terminal.onKeyWithoutControl = { [weak self] event in
            self?.takeControlForTypedKey(event) ?? false
        }
        terminal.onKeyUpWithoutControl = { [weak self] event in
            self?.holdKeyReleaseForTakeover(event) ?? false
        }
        terminal.onProgramStatus = { [weak self] report in
            Task { @MainActor [weak self] in
                guard let self else { return }
                #if DEBUG || MYTERM_RUST_WORKSPACES
                if self.rustWorkspace != nil, !self.isRunning { return }
                #endif
                self.onEvent?(.programStatus(report))
            }
        }
        terminal.onShellReady = { [weak self] token in
            Task { @MainActor [weak self] in
                self?.receiveShellReadiness(token)
            }
        }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        terminal.onShellActivity = { [weak self] activity in
            guard let self, self.usesPreviousLocalServer else { return }
            switch activity {
            case .prompt:
                guard self.lastTerminalSubmission?.revision == self.terminalInputRevision,
                      self.canAutomaticallyMovePreviousServer(agent: nil) else { return }
                self.onEvent?(.shellPromptReady(inputRevision: self.terminalInputRevision))
            case .busy:
                self.onEvent?(.shellCommandStarted)
            }
        }
        #endif
        terminal.autoresizingMask = [.width, .height]
        terminal.apply(runtimeConfiguration: configuration.runtimeConfiguration)
        if let restoredOutput = configuration.restoredOutput {
            terminal.presentPersistedOutput(restoredOutput)
        }
    }

    public func terminalView() -> NSView {
        terminal
    }

    public func start() throws {
        guard !isRunning, persistentStartTask == nil else { return }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            try startRustWorkspace(.restore)
            return
        }
        #endif
        try startNewProcess(runInitialCommand: true)
    }

    private func startNewProcess(runInitialCommand: Bool,
                                 replacingLostRustSession: (sessionID: UUID, clientID: UUID)? = nil) throws {
        guard !isRunning, persistentStartTask == nil else { return }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        cancelAutomaticReattach()
        #endif
        pendingStartDisposition = .attach

        didTerminate = false
        remoteGeneration = UUID()
        remoteGeometry = TerminalRemoteGeometry(
            generation: remoteGeneration,
            columns: terminal.getTerminal().cols,
            rows: terminal.getTerminal().rows
        )
        remoteSequence = 0
        remoteReplayBuffer.removeAll(keepingCapacity: true)
        remoteReplayHead = 0
        remoteReplayBytes = 0
        var environment = configuration.environment
        environment["MYTERM_PERSISTENT_SCROLLBACK_LINES"] = String(min(runtimeConfiguration.scrollbackLines, 100_000))
        startupReadinessTimer?.invalidate()
        startupReadinessTimer = nil
        startupToken = nil
        startupCommandOverdue = false
        var arguments = configuration.shellArguments
        // Fish only reports its prompt through this script, and a shell that never had it cannot be
        // given a command after a restart. It does nothing without a startup token.
        if configuration.shell.lastPathComponent == "fish", let resources = environment["MYTERM_RESOURCE_DIR"],
           FileManager.default.isReadableFile(atPath: "\(resources)/myterm-fish-startup.fish") {
            let path = "\(resources)/myterm-fish-startup.fish".replacingOccurrences(of: "'", with: "'\\''")
            arguments += ["--init-command", "source '\(path)'"]
        }
        // Bash only announces its prompt through MyTerm's hook in its login profile, and a pane that
        // gets an agent later cannot be restored without it. This is the same guarded, idempotent
        // line the app already adds when a startup command needs it, and it adds nothing when it
        // is there. A profile that cannot be written is left alone, and a restore reports that the
        // shell has no hook instead.
        if configuration.shell.lastPathComponent == "bash", let resources = environment["MYTERM_RESOURCE_DIR"],
           FileManager.default.isReadableFile(atPath: "\(resources)/myterm-bash-startup") {
            let home = environment["HOME"] ?? ProcessInfo.processInfo.environment["HOME"]
                ?? FileManager.default.homeDirectoryForCurrentUser.path
            do { _ = try BashStartupIntegration.install(in: URL(fileURLWithPath: home, isDirectory: true)) }
            catch {
                Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                    .trace("The bash startup hook could not be installed: \(error.localizedDescription, privacy: .public)")
            }
        }
        var startupFailure: TerminalSessionFailure?
        // A resume the server will run needs the same proof the shell is at a prompt, but it is the
        // server that waits for it, so the app keeps no startup token for it.
        let commandPending = runInitialCommand && configuration.initialCommand?.isEmpty == false
        if commandPending || deferredRestoreRun != nil {
            let token = UUID().uuidString
            // A resume the app may have to type itself waits for this token like any startup command.
            startupToken = token
            environment["MYTERM_STARTUP_TOKEN"] = token
            environment["MYTERM_STARTUP_PARENT_PID"] = String(getpid())
            do {
                switch configuration.shell.lastPathComponent {
                case "zsh":
                    guard let zdotdir = environment["ZDOTDIR"],
                          let readiness = try? String(contentsOfFile: "\(zdotdir)/_myterm_startup", encoding: .utf8),
                          readiness.hasPrefix("# MyTerm shell readiness v1\n") else {
                        throw TerminalSessionFailure(message: "The zsh startup integration is unavailable. The saved command was not sent.")
                    }
                case "bash":
                    guard let resources = environment["MYTERM_RESOURCE_DIR"],
                          FileManager.default.isReadableFile(atPath: "\(resources)/myterm-bash-startup") else {
                        throw TerminalSessionFailure(message: "The bash startup integration is unavailable. The saved command was not sent.")
                    }
                    let home = environment["HOME"] ?? ProcessInfo.processInfo.environment["HOME"]
                        ?? FileManager.default.homeDirectoryForCurrentUser.path
                    _ = try BashStartupIntegration.install(in: URL(fileURLWithPath: home, isDirectory: true))
                case "fish":
                    guard let resources = environment["MYTERM_RESOURCE_DIR"],
                          FileManager.default.isReadableFile(atPath: "\(resources)/myterm-fish-startup.fish") else {
                        throw TerminalSessionFailure(message: "The fish startup integration is unavailable. The saved command was not sent.")
                    }
                default:
                    throw TerminalSessionFailure(message: "Automatic startup commands require zsh, bash or fish. Run the saved command manually in this custom shell.")
                }
            } catch {
                let failure = TerminalSessionFailure(message: error.localizedDescription)
                startupFailure = failure
                // Without the integration no prompt is ever announced, so nothing is typed.
                fallbackResume.block(failure)
                startupToken = nil
                environment.removeValue(forKey: "MYTERM_STARTUP_TOKEN")
                environment.removeValue(forKey: "MYTERM_STARTUP_PARENT_PID")
            }
        }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if let rustWorkspace {
            let previous = try rustWorkspace.backend.selection(paneID: rustWorkspace.paneID)
            if let replacingLostRustSession {
                guard previous?.sessionID == replacingLostRustSession.sessionID,
                      previous?.clientID == replacingLostRustSession.clientID else {
                    throw LocalRustTerminalError.controlChanged
                }
            }
            try launchRustWorkspace(pane: rustWorkspace, replacing: previous, environment: environment,
                                    arguments: arguments, startupFailure: startupFailure, runInitialCommand: runInitialCommand)
            return
        }
        #endif
        if let identifier = configuration.continuityIdentifier,
           let directory = configuration.continuityDirectory {
            let shell = configuration.shell
            let workingDirectory = configuration.workingDirectory
            let processEnvironment = Self.processEnvironment(overrides: environment)
            let launchArguments = arguments
            let columns = terminal.getTerminal().cols
            let rows = terminal.getTerminal().rows
            let imageGeometry = imageHostGeometry
            let preparedFailure = startupFailure
            let helperURL = configuration.continuityHelperURL
            terminal.acceptsUserInput = false
            terminal.setConnectionPending(true)
            // Process launch and the socket handshake can wait on another process. They must
            // not serialize the main thread while dozens of saved panes are being restored.
            persistentStartTask = Task { @MainActor in
                let result = await PersistentTerminalConnection.connectAsync(identifier: identifier, namespace: directory,
                    shell: shell, arguments: launchArguments, environment: processEnvironment,
                    directory: workingDirectory, columns: columns, rows: rows, helperURL: helperURL,
                    imageGeometry: imageGeometry)
                defer { self.persistentStartTask = nil; self.terminal.setConnectionPending(false) }
                switch result {
                case .success(let connection):
                    if self.pendingStartDisposition != .attach {
                        if self.pendingStartDisposition == .stop {
                            do { try await connection.stop() }
                            catch {
                                connection.closeConnection()
                                await self.stopPersistentHost(identifier: identifier, directory: directory)
                            }
                        }
                        connection.closeConnection()
                        return
                    }
                    do {
                        try self.attachPersistentConnection(connection, startupFailure: preparedFailure)
                        self.terminal.acceptsUserInput = !self.remoteControllerActive
                    } catch {
                        connection.closeConnection()
                        self.persistentConnection = nil
                        self.isRunning = false
                        self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
                    }
                case .failure(let error):
                    if self.pendingStartDisposition == .stop {
                        await self.stopPersistentHost(identifier: identifier, directory: directory)
                    } else if self.pendingStartDisposition == .attach {
                        self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
                    }
                }
            }
            return
        }
        terminal.startProcess(executable: configuration.shell.path, args: arguments,
            environment: Self.processEnvironment(overrides: environment),
            execName: "-\(configuration.shell.lastPathComponent)",
            currentDirectory: configuration.workingDirectory.path)
        try finishStartup(startupFailure: startupFailure)
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    private func launchRustWorkspace(pane: RustWorkspace,
                                     replacing previous: LocalRustWorkspaceBackend.Selection?,
                                     environment: [String: String], arguments: [String],
                                     startupFailure: TerminalSessionFailure?, runInitialCommand: Bool) throws {
        let selection = try pane.backend.recordLaunch(paneID: pane.paneID, replacing: previous)
        launchSubmitted = false
        let launchEnvironment = Self.processEnvironmentValues(overrides: environment)
        let size = SessionHostGeometry.fit(columns: terminal.getTerminal().cols, rows: terminal.getTerminal().rows)
        let useCheckpoint = selection.route != nil || LocalRustWorkspaceBackend.usesCheckpointProtocol
        let cellPixels = useCheckpoint ? rustCellPixels : nil
        let launch = LocalRustTerminalConnection.WorkspaceLaunch(
            shell: configuration.shell.path, arguments: arguments,
            cwd: configuration.workingDirectory.path, environment: launchEnvironment,
            columns: size.columns, rows: size.rows, cellWidth: cellPixels?.width, cellHeight: cellPixels?.height,
            scrollback: useCheckpoint ? min(runtimeConfiguration.scrollbackLines, 100_000) : nil)
        startRustAttachment(selection: selection, launch: launch, startupFailure: startupFailure,
                            runInitialCommand: runInitialCommand)
    }

    private func startRustWorkspace(_ startup: RustStartup, singleAttempt: Bool = false) throws {
        guard let rustWorkspace else { return }
        cancelAutomaticReattach()
        rustStartupRetry = nil
        switch startup {
        case .restore:
            if let selection = try rustWorkspace.backend.selection(paneID: rustWorkspace.paneID) {
                startRustAttachment(selection: selection, restoresLostShell: true, rejoinsAgentWhenLost: true)
            } else if let identifier = configuration.continuityIdentifier,
                      let directory = configuration.continuityDirectory {
                attachLegacyWorkspaceHost(identifier: identifier, directory: directory)
            } else {
                try startNewProcess(runInitialCommand: true)
            }
        case .reattach:
            guard let selection = try rustWorkspace.backend.selection(paneID: rustWorkspace.paneID) else {
                throw LocalRustTerminalError.missingSession
            }
            startRustAttachment(selection: selection, restoresLostShell: true, rejoinsAgentWhenLost: true,
                resuming: selection == rustSelection && rustAppliedSequence != nil && isRunning,
                singleAttempt: singleAttempt)
        case .replace:
            let runsRestoreCommand = prepareRestartAfterLostShell()
            try startNewProcess(runInitialCommand: runsRestoreCommand)
        }
    }

    /// A shell that was lost, such as in a restart, comes back running only the agent conversation
    /// that was in it. The user's own startup command is not repeated. A conversation belongs to its
    /// folder, so a folder that is gone leaves a plain shell instead of a resume with nothing to find.
    /// Returns whether a command is left to run.
    private func prepareRestartAfterLostShell() -> Bool {
        var isDirectory: ObjCBool = false
        let directory = restoreDirectory.flatMap {
            FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory) && isDirectory.boolValue ? $0 : nil
        }
        let command = restoreDirectory == nil || directory != nil ? restoreCommand : nil
        // The server runs it after attaching, so a resume that fails early is retried the way a
        // restore after a restart is. Nothing is typed at launch.
        deferredRestoreRun = command?.isEmpty == false ? command : nil
        fallbackResume = DeferredResume(command: deferredRestoreRun)
        configuration = configuration.restarting(running: nil, in: directory)
        return false
    }

    public func setRestoreCommand(_ command: String?, directory: URL?, rearmID: String?) {
        // The ID names the agent run and stays with it, so every report of that run says the same
        // thing and the server can tell a repeat from a new decision.
        let newID = command == nil ? nil : (rearmID ?? restoreRearmID)
        var cancellationNotice: String?
        if deferredRestoreRun != nil {
            fallbackResume.replace(command: command)
            deferredRestoreRun = command
        } else if fallbackResume.command != command || restoreRearmID != newID || restoreDirectory != directory {
            // A decline only authorizes fallback for the exact request the server saw.
            cancellationNotice = fallbackResume.cancel(
                currentCommand: command, previousRearm: restoreRearmID, currentRearm: newID
            )
        }
        guard restoreCommand != command || restoreDirectory != directory || restoreRearmID != newID else { return }
        restoreRearmID = newID
        restoreCommand = command
        restoreDirectory = directory
        if let cancellationNotice { onEvent?(.runtimeNotice(cancellationNotice)) }
        // A shell reports its folder on every cd. Only where it settles needs to reach the server.
        restorePublishTask?.cancel()
        restorePublishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.publishRestoreCommand(force: true)
        }
    }

    public func retryRestoreCommand(_ command: String, directory: URL, rearmID: String) -> Bool {
        guard isRunning, !isStarting, rustWorkspace != nil, rustConnection != nil, rustSelection != nil,
              !remoteControllerActive, activeForegroundProcessName == nil else { return false }
        restorePublishTask?.cancel()
        restoreRearmID = rearmID
        restoreCommand = command
        restoreDirectory = directory
        deferredRestoreRun = nil
        fallbackResume = DeferredResume(command: command)
        // The shell is already at its prompt, so no readiness report is coming.
        fallbackResume.shellReady()
        publishRestoreCommand(runningNow: command, retry: true)
        return true
    }

    private func nextRestoreRevision() -> UInt64 {
        // Time-based, so a later run of the app is ahead of an earlier one the server still knows.
        restoreRevision = max(restoreRevision + 1, UInt64(Date().timeIntervalSince1970 * 1_000))
        return restoreRevision
    }

    /// The server keeps the command so it can bring the pane back on its own, and runs it, with
    /// its waits and retries, when asked to. Each request carries a revision so an older one that
    /// arrives late cannot undo a newer one, and a request whose reply was lost is repeated, not
    /// replaced by typing the command here. Only a server that says it cannot do this leaves the
    /// typing to the app, and only for the attachment the request was made for.
    private func publishRestoreCommand(runningNow: String? = nil, retry: Bool = false, force: Bool = false) {
        guard let rustWorkspace, let selection = rustSelection else { return }
        // A shell that attaches with nothing to say needs no request. A change, even to nothing,
        // always goes out, because the server may still hold what it replaces.
        guard force || runningNow != nil || restoreCommand != nil || restoreDirectory != nil else { return }
        let (command, directory) = (restoreCommand, restoreDirectory)
        let revision = nextRestoreRevision()
        let rearm = restoreRearmID
        let requestedRun = runningNow.map { command ?? $0 }
        let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
        Task { @MainActor in
            var attempt = 0
            while rustSelection == selection {
                if let requestedRun,
                   fallbackResume.command != requestedRun || restoreCommand != command ||
                   restoreRearmID != rearm || restoreDirectory != directory { return }
                do {
                    let outcome = try await rustWorkspace.backend.saveRestore(
                        selection: selection, command: command ?? runningNow, directory: directory,
                        runNow: runningNow != nil, retry: retry, revision: revision, rearm: rearm)
                    logger.trace("Server restore command \(String(describing: outcome), privacy: .public)")
                    guard rustSelection == selection else { return }
                    switch outcome {
                    case .saved:
                        if let requestedRun, fallbackResume.command == requestedRun,
                           restoreCommand == command, restoreRearmID == rearm, restoreDirectory == directory {
                            fallbackResume.replace(command: nil)
                        }
                    case .unsupported:
                        guard let requestedRun, fallbackResume.command == requestedRun,
                              restoreCommand == command, restoreRearmID == rearm, restoreDirectory == directory else { break }
                        // A failed request might have reached the server before its reply was lost.
                        guard attempt == 0 else {
                            fallbackResume.replace(command: nil)
                            onEvent?(.runtimeNotice(DeferredResume.uncertainNotice(command: requestedRun)))
                            break
                        }
                        fallbackResume.serverCannotRun()
                        typeFallbackResumeIfReady()
                    case .completed:
                        // The agent already finished on its own, which this pane was not told. It
                        // is at a prompt with no conversation to rejoin, unless a newer run has
                        // been installed since this request was sent.
                        guard Self.completionStillApplies(
                            requestCommand: command, requestRearm: rearm,
                            currentCommand: restoreCommand, currentRearm: restoreRearmID) else { break }
                        restoreCommand = nil
                        restoreRearmID = nil
                        onEvent?(.idleShellStarted)
                    }
                    return
                } catch LocalRustTerminalError.missingSession {
                    return
                } catch {
                    attempt += 1
                    logger.trace("Could not save the server restore command: \(error.localizedDescription, privacy: .public)")
                    guard attempt < 4 else {
                        if let requestedRun, rustSelection == selection, fallbackResume.command == requestedRun,
                           restoreCommand == command, restoreRearmID == rearm, restoreDirectory == directory {
                            fallbackResume.replace(command: nil)
                            onEvent?(.runtimeNotice(DeferredResume.uncertainNotice(command: requestedRun)))
                        }
                        return
                    }
                    try? await Task.sleep(for: .seconds(attempt))
                }
            }
        }
    }

    /// A reply about an older request says nothing about a run that replaced it.
    nonisolated static func completionStillApplies(requestCommand: String?, requestRearm: String?,
                                       currentCommand: String?, currentRearm: String?) -> Bool {
        requestCommand == currentCommand && requestRearm == currentRearm
    }

    private func typeFallbackResumeIfReady() {
        if let blocked = fallbackResume.takeBlocked() {
            onEvent?(.fallbackResumeDispatchFailed(command: blocked.command, rearmID: restoreRearmID, failure: blocked.failure))
        } else if let command = fallbackResume.take() {
            typeRestoreCommand(command)
        } else if let command = fallbackResume.takePreempted() {
            onEvent?(.runtimeNotice("MyTerm did not resume the agent because you had started typing. Run it when ready: \(command)"))
        }
    }

    /// A server that cannot run the resume leaves it to the app, without retries.
    private func typeRestoreCommand(_ command: String) {
        guard isRunning, rustWorkspace != nil else { return }
        do { try sendProcessInput(Data((command + "\n").utf8)) }
        catch TerminalRemoteSessionError.notRunning,
              TerminalRemoteSessionError.inputTemporarilyUnavailable,
              LocalRustTerminalError.backpressure,
              LocalRustTerminalError.inputQueueFull {
            // These errors happen before the input is queued. A later transport failure cannot
            // establish whether the shell received the command.
            let failure = TerminalSessionFailure(message: "The terminal could not accept the saved resume command.")
            onEvent?(.fallbackResumeDispatchFailed(command: command, rearmID: restoreRearmID, failure: failure))
        } catch { onEvent?(.runtimeOperationFailed(TerminalSessionFailure(message: error.localizedDescription))) }
    }

    private func attachLegacyWorkspaceHost(identifier: UUID, directory: URL) {
        cancelAutomaticReattach()
        pendingStartDisposition = .attach
        rustRecovery?.action = nil
        terminal.setConnectionPending(true)
        persistentStartTask = Task { @MainActor in
            let result = await connectToLegacyWorkspaceHost(identifier: identifier, directory: directory)
            persistentStartTask = nil
            terminal.setConnectionPending(false)
            guard pendingStartDisposition == .attach else {
                if case .success(let connection) = result { connection.closeConnection() }
                if pendingStartDisposition == .stop { await stopPersistentHost(identifier: identifier, directory: directory) }
                return
            }
            do {
                switch result {
                case .success(let connection):
                    try adoptLegacyWorkspaceConnection(connection)
                    onEvent?(.transportAttached)
                case .failure(PersistentTerminalConnection.AttachError.noExistingHost):
                    try startNewProcess(runInitialCommand: true)
                case .failure(let error):
                    throw error
                }
            } catch {
                rustStartupRetry = .restore
                rustRecovery?.action = .retryStartup
                onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
            }
        }
    }

    private func connectToLegacyWorkspaceHost(identifier: UUID, directory: URL) async -> Result<PersistentTerminalConnection, Error> {
        await PersistentTerminalConnection.connectAsync(identifier: identifier, namespace: directory,
            shell: configuration.shell, arguments: [], environment: Self.processEnvironment(overrides: configuration.environment),
            directory: configuration.workingDirectory, columns: terminal.getTerminal().cols,
            rows: terminal.getTerminal().rows, helperURL: configuration.continuityHelperURL, existingOnly: true)
    }

    private func adoptLegacyWorkspaceConnection(_ connection: PersistentTerminalConnection) throws {
        do {
            try attachPersistentConnection(connection, startupFailure: nil)
        } catch {
            connection.closeConnection()
            persistentConnection = nil
            isRunning = false
            throw error
        }
        if let rustWorkspace { migratedLegacyWorkspace = rustWorkspace }
        rustWorkspace = nil
        rustRecovery = nil
        terminal.acceptsUserInput = !remoteControllerActive
    }

    private func restoreLegacyWorkspaceRecovery() {
        guard let workspace = migratedLegacyWorkspace else { return }
        useRustWorkspaceBackend(workspace.backend, paneID: workspace.paneID)
        rustStartupRetry = .restore
        rustRecovery?.action = .retryStartup
    }

    func useRustWorkspaceBackend(_ backend: LocalRustWorkspaceBackend, paneID: UUID) {
        rustWorkspace = (backend, paneID)
        rustRecovery = LocalRustWorkspaceRecovery()
        terminal.acceptsUserInput = false
        terminal.onPersistentInput = { [weak self] bytes in
            guard let self, self.isRunning, self.rustMaySendInput else { return }
            self.fallbackResume.userTyped()
            do { try self.sendProcessInput(bytes) }
            catch { self.onEvent?(.runtimeNotice(error.localizedDescription)) }
        }
        terminal.onPersistentResizeRequest = { [weak self] columns, rows in
            guard let self, !self.remoteControllerActive else { return }
            self.resize(columns: columns, rows: rows)
        }
        terminal.onProgramStatusProbe = { [weak self] in
            guard let self, self.rustAppliesLiveEvent, self.isRunning, self.rustMaySendInput else { return }
            try? self.sendProcessInput(Data(ProgramStatusReport.probeReply.utf8))
        }
        terminal.onPersistentResize = { [weak self] columns, rows in
            self?.recordRemoteGeometry(columns: columns, rows: rows)
        }
        terminal.onPersistentImageGeometryChanged = { [weak self] in self?.resizeRustToFit() }
    }

    public func performRustRecoveryAction() {
        // A close that is under way owns the pane until it succeeds or fails.
        guard let rustWorkspace, let action = rustRecovery?.action, persistentStartTask == nil,
              suspendedWait == nil else { return }
        resetAutomaticReattachBackoff()
        do {
            switch action {
            case .reattach:
                if autoReattachTask != nil {
                    // The pane is already waiting for the server. Asking again means "try now", and
                    // a second attach would race the one that wakes up.
                    rustWorkspace.backend.nudgeServerProbe()
                    return
                }
                try startRustWorkspace(.reattach)
            case .startNewShell:
                try startRustWorkspace(.replace)
            case .retryStartup:
                guard let rustStartupRetry else { return }
                try startRustWorkspace(rustStartupRetry)
            case .takeControl:
                guard let rustController, let rustConnection else { return }
                try rustConnection.takeWorkspaceControl(observed: rustController)
                rustRecovery?.action = nil
            }
        } catch {
            onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
        }
    }

    public func waitForPendingRustWorkspaceStart() async {
        guard rustWorkspace != nil else { return }
        // This is the close path's first step, ahead of its first request to the server. A pane
        // that is about to be stopped must not also be waiting to start itself.
        suspendAutomaticReattach()
        // An attach that is still running can run out of its window into a wait of its own, so
        // nothing is live only once the last of them has been suspended too.
        while let task = persistentStartTask {
            await task.value
            suspendAutomaticReattach()
        }
    }

    public var usesPreviousLocalServer: Bool {
        isRunning && (migratedLegacyWorkspace != nil || rustSelection.map { $0.route == nil } == true)
    }

    public var canMoveToCurrentLocalServer: Bool {
        usesPreviousLocalServer && !isStarting && !remoteControllerActive
    }

    public func canAutomaticallyMovePreviousServer(agent: String?) -> Bool {
        guard canMoveToCurrentLocalServer, let shell = attachedShellPID else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let shellGroup = getpgid(shell)
        guard proc_pidinfo(shell, PROC_PIDTBSDINFO, 0, &info, size) == size,
              let foreground = pid_t(exactly: info.e_tpgid), foreground > 0, shellGroup > 0 else { return false }
        guard let agent else {
            // A process that replaced the shell with exec can still have its PID and group.
            return foreground == shellGroup && ["zsh", "bash", "fish", "sh"].contains(Self.processGroupName(shell))
                && Self.childProcesses(of: shell) == []
        }
        guard foreground != shellGroup else { return false }
        let owner = Self.rustForegroundProcess(group: foreground)
        guard owner.name == agent || (agent == "codex" && CodexLauncher(rawValue: owner.name) != nil) else { return false }

        // Allow only the foreground agent and any wrappers leading to it. A shell or
        // agent can still own background work after an agent reports an idle prompt.
        var parent = shell
        for _ in 0..<16 {
            guard let children = Self.childProcesses(of: parent) else { return false }
            if parent == owner.pid { return children.isEmpty && getpgid(parent) == foreground }
            guard children.count == 1, let child = children.first, child > 0, getpgid(child) == foreground else { return false }
            parent = child
        }
        return false
    }

    private static func childProcesses(of parent: pid_t) -> [pid_t]? {
        var children = [pid_t](repeating: 0, count: 2)
        errno = 0
        let count = children.withUnsafeMutableBytes {
            proc_listchildpids(parent, $0.baseAddress, Int32($0.count))
        }
        guard errno == 0, count >= 0, count < children.count else { return nil }
        return Array(children.prefix(Int(count)))
    }

    public func setLegacyMigrationInputFenced(_ fenced: Bool) {
        legacyMigrationInputFenced = fenced
        if rustWorkspace != nil { updateRustInputAvailability() }
        else { terminal.acceptsUserInput = isRunning && !isStarting && !remoteControllerActive && !fenced }
    }

    public func startOnCurrentLocalServer() throws {
        guard !isRunning, persistentStartTask == nil, let rustWorkspace,
              try rustWorkspace.backend.selection(paneID: rustWorkspace.paneID) == nil else {
            throw TerminalSessionFailure(message: "This terminal still has a saved server attachment.")
        }
        try startNewProcess(runInitialCommand: true)
    }

    public func stopAttachedLegacyWorkspace() async throws -> Bool {
        guard migratedLegacyWorkspace != nil, let connection = persistentConnection,
              let identifier = configuration.continuityIdentifier,
              let directory = configuration.continuityDirectory else { return false }
        terminal.acceptsUserInput = false
        persistentConnection = nil
        isRunning = false
        stopWorkingDirectoryPolling()
        do {
            try await connection.stop()
            return true
        } catch {
            connection.closeConnection()
            switch await connectToLegacyWorkspaceHost(identifier: identifier, directory: directory) {
            case .success(let replacement):
                do { try adoptLegacyWorkspaceConnection(replacement) }
                catch {
                    restoreLegacyWorkspaceRecovery()
                    onEvent?(.transportInterrupted(error.localizedDescription))
                }
            case .failure(PersistentTerminalConnection.AttachError.noExistingHost):
                return true
            case .failure(let failure):
                restoreLegacyWorkspaceRecovery()
                onEvent?(.transportInterrupted(failure.localizedDescription))
            }
            throw error
        }
    }

    private var connectionLabelTask: Task<Void, Never>?

    /// A pane that is only getting back to its shell after a restart says nothing for the first few
    /// seconds, as the app's own notice does, so a quick restart leaves no label to flash and vanish.
    private func showRustConnectionPending(resuming: Bool) {
        connectionLabelTask?.cancel()
        connectionLabelTask = nil
        // Whenever an outage is recorded, not only on a resume: a restart that brings the shell back
        // as a new run reattaches fresh, and is the same quick restart.
        let outage = rustReconnectGap.elapsed() != nil
        guard let remaining = rustReconnectGap.labelDelay(grace: reconnectNoticeGrace) else {
            terminal.setConnectionPending(true, reconnecting: resuming || outage)
            return
        }
        connectionLabelTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: remaining) }
            catch { return }
            // The pane may have come back, or ended, while this waited.
            guard let self, !Task.isCancelled, self.persistentStartTask != nil, !self.didTerminate else { return }
            self.terminal.setConnectionPending(true, reconnecting: true)
        }
    }

    private func hideRustConnectionPending() {
        connectionLabelTask?.cancel()
        connectionLabelTask = nil
        terminal.setConnectionPending(false)
    }

    private func startRustAttachment(selection: LocalRustWorkspaceBackend.Selection,
                                     launch: LocalRustTerminalConnection.WorkspaceLaunch? = nil,
                                     startupFailure: TerminalSessionFailure? = nil, runInitialCommand: Bool = false,
                                     restoresLostShell: Bool = false, rejoinsAgentWhenLost: Bool = false,
                                     resuming: Bool = false, singleAttempt: Bool = false) {
        guard let rustWorkspace else { return }
        cancelAutomaticReattach()
        pendingStartDisposition = .attach
        rustRecovery?.action = nil
        showRustConnectionPending(resuming: resuming)
        persistentStartTask = Task { @MainActor [self] in
            var lostSavedShell = false
            var attachFresh = false
            var retryAfterServerStart = false
            defer {
                persistentStartTask = nil
                hideRustConnectionPending()
                updateRustInputAvailability()
                if pendingStartDisposition == .stop {
                    let observed = rustController
                    closeRustAttachment()
                    stopRustWorkspace(rustWorkspace, observed: observed)
                } else if pendingStartDisposition == .detach {
                    closeRustAttachment()
                } else if lostSavedShell {
                    do {
                        if try rustWorkspace.backend.selection(paneID: rustWorkspace.paneID) != selection {
                            try startRustWorkspace(.reattach)
                        } else if rejoinsAgentWhenLost {
                            // A server that could not restore the shell leaves it to the app. The
                            // connection can still read as running while it is being dropped.
                            closeRustAttachment()
                            try startNewProcess(runInitialCommand: prepareRestartAfterLostShell(),
                                replacingLostRustSession: (selection.sessionID, selection.clientID))
                        } else {
                            try startNewProcess(runInitialCommand: true,
                                replacingLostRustSession: (selection.sessionID, selection.clientID))
                        }
                    } catch { rustAttachmentFailed(error) }
                } else if attachFresh {
                    do { try startRustWorkspace(.reattach) } catch { rustAttachmentFailed(error) }
                } else if retryAfterServerStart {
                    startRustAttachment(selection: selection, restoresLostShell: restoresLostShell,
                                        rejoinsAgentWhenLost: rejoinsAgentWhenLost)
                }
            }
            do {
                let attached = try await openRustAttachment(
                    selection: selection, on: rustWorkspace.backend, launch: launch, resuming: resuming,
                    singleAttempt: singleAttempt)
                guard pendingStartDisposition == .attach else {
                    attached.connection.disconnect()
                    return
                }
                if !resuming {
                    try importRustAttachment(attached.state, from: attached.connection,
                                             launch: attached.launched ? launch : nil, replay: selection.route != nil)
                }
                rustConnection = attached.connection
                rustShellPID = attached.state.shellPID
                rustSelection = selection
                isRunning = true
                automaticReattachAttempted = false
                resetAutomaticReattachBackoff()
                startedServerForLostShell = false
                let runNow = deferredRestoreRun
                deferredRestoreRun = nil
                publishRestoreCommand(runningNow: runNow)
                applyRustController(attached.state.control)
                onEvent?(.transportAttached)
                let gapWasNoticeable = rustReconnectGap.reattached(grace: reconnectNoticeGrace)
                if rustInputDeliveryUncertain {
                    rustInputDeliveryUncertain = false
                    if UncertainInput.isWorthSaying(shellChanged: rustUncertainShellPID != attached.state.shellPID,
                                                    gapWasNoticeable: gapWasNoticeable) {
                        onEvent?(.runtimeNotice(UncertainInput.message))
                    }
                }
                if let token = deferredRustStartupToken {
                    deferredRustStartupToken = nil
                    receiveShellReadiness(token)
                }
                if !resuming {
                    recordRemoteGeometry(columns: terminal.getTerminal().cols, rows: terminal.getTerminal().rows)
                    try finishStartup(startupFailure: attached.launched ? startupFailure : nil,
                                      runInitialCommand: runInitialCommand && attached.launched)
                    if attached.state.shellReady, let startupToken { receiveShellReadiness(startupToken) }
                }
                let currentSession: @MainActor () -> SwiftTermTerminalSession? = { [weak self] in self }
                rustReadTask = Task { @MainActor in
                    await Self.readRustEvents(attached.connection, session: currentSession)
                }
                // A pane whose agent is about to be resumed is not idle, and reporting it so would make
                // the app forget the conversation it is about to rejoin.
                if attached.launched, startupToken == nil, runNow == nil,
                   (!runInitialCommand || configuration.initialCommand == nil) {
                    onEvent?(.idleShellStarted)
                }
            } catch {
                guard pendingStartDisposition == .attach else { return }
                // The launch was withdrawn because its pane is being closed.
                if error is CancellationError {
                    if let launch, !launchSubmitted, rustWorkspace.backend.isStopping(paneID: rustWorkspace.paneID) {
                        // If that close fails the pane is still here, and so is the launch it owes.
                        launchAwaitingServer = LaunchAwaitingServer(
                            selection: selection, launch: launch, startupFailure: startupFailure,
                            runInitialCommand: runInitialCommand)
                        suspendedWait = (selection, false)
                    } else {
                        launchAwaitingServer = nil
                    }
                    return
                }
                // A server still missing after the whole window may only be a delayed owner that has
                // yet to restore this pane, so the pane offers to reattach rather than a new shell.
                if resuming && Self.canRetryRustAttachment(error, resuming: true) {
                    rustRecovery?.action = .reattach
                    let waiting = waitForServerThenReattach(toleratingMissingServer: true)
                    let unavailable = waiting ? LocalRustTerminalError.serverWaitingMessage
                        : LocalRustTerminalError.frontendUnavailable.localizedDescription
                    // The input warning is given when the pane comes back, if the gap was long enough.
                    onEvent?(.transportInterrupted(unavailable))
                    return
                }
                if resuming, case LocalRustTerminalError.replayGap = error, !automaticReattachAttempted {
                    // The server restarted and may have brought this shell back as a new run, which
                    // the old output cannot continue. Its current screen is one fresh attach away.
                    automaticReattachAttempted = true
                    // The fresh attach is the same outage, so its start and any unacknowledged
                    // input are kept for the notice that follows it.
                    closeRustAttachment(keepingOutage: true)
                    attachFresh = true
                    return
                }
                if restoresLostShell, !startedServerForLostShell,
                   case LocalRustTerminalError.missingServer = error {
                    // Starting the server brings back the shells it saved. Replacing this one before
                    // that would leave two shells, and two agents, in the same conversation.
                    do {
                        try await rustWorkspace.backend.checkServerForNewSessions()
                        guard pendingStartDisposition == .attach else { return }
                        startedServerForLostShell = true
                        retryAfterServerStart = true
                        return
                    } catch let notReady where Self.canRetryRustAttachment(notReady) {
                        // Started, but not answering yet (still restoring, or slow to open its
                        // socket). A replacement now could duplicate a shell the server is about to
                        // restore, so the pane keeps its saved shell and waits for the server.
                        rustAttachmentFailed(notReady)
                        return
                    } catch {
                        Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                            .trace("Could not start the server before replacing a lost shell: \(error.localizedDescription, privacy: .public)")
                    }
                }
                if restoresLostShell {
                    do {
                        lostSavedShell = try await isRestoreShellGone(selection, backend: rustWorkspace.backend, after: error)
                    } catch {
                        guard pendingStartDisposition == .attach else { return }
                        rustAttachmentFailed(error)
                        return
                    }
                }
                if pendingStartDisposition == .attach && !lostSavedShell {
                    if let launch, !launchSubmitted {
                        launchAwaitingServer = LaunchAwaitingServer(
                            selection: selection, launch: launch, startupFailure: startupFailure,
                            runInitialCommand: runInitialCommand)
                    }
                    rustAttachmentFailed(error)
                    // Only a wait carries the launch forward. A failure that needs the person drops it.
                    if rustRecovery?.isWaitingForServer != true { launchAwaitingServer = nil }
                }
            }
        }
    }

    /// False only for a confirmed withdrawal: the pane is closing or its saved shell is gone or
    /// replaced. A selection that cannot be read says nothing about that, so it is an error the
    /// pane reports rather than a quiet cancellation.
    private func launchIsStillWanted(_ selection: LocalRustWorkspaceBackend.Selection,
                                     on backend: LocalRustWorkspaceBackend) throws -> Bool {
        guard pendingStartDisposition == .attach, let workspace = rustWorkspace,
              !backend.isStopping(paneID: workspace.paneID) else { return false }
        return try backend.selection(paneID: workspace.paneID) == selection
    }

    private func isRestoreShellGone(_ selection: LocalRustWorkspaceBackend.Selection,
                                   backend: LocalRustWorkspaceBackend, after error: Error) async throws -> Bool {
        switch error {
        case LocalRustTerminalError.missingServer:
            return true
        case LocalRustTerminalError.missingSession:
            // Older servers can also report a missing session for a checkpoint mismatch.
            do {
                let probe = try await backend.connect(selection, starting: false)
                defer { probe.disconnect() }
                _ = try await probe.workspaceControl(sessionID: selection.sessionID, clientID: selection.clientID)
            } catch LocalRustTerminalError.missingServer, LocalRustTerminalError.missingSession {
                return true
            }
            throw LocalRustTerminalError.checkpointUnavailable
        default:
            return false
        }
    }

    private struct RustAttachment {
        let connection: LocalRustTerminalConnection
        let state: LocalRustTerminalConnection.WorkspaceAttachment
        let launched: Bool
    }

    private func openRustAttachment(selection: LocalRustWorkspaceBackend.Selection, on backend: LocalRustWorkspaceBackend,
                                    launch: LocalRustTerminalConnection.WorkspaceLaunch?,
                                    resuming: Bool, singleAttempt: Bool) async throws -> RustAttachment {
        let replay = selection.route != nil
        var checkpoint = replay || LocalRustWorkspaceBackend.usesCheckpointProtocol
        var triedLegacyFallback = false
        // A pane woken by the shared probe makes one attempt. If the server is up but not ready, the
        // pane's own backoff paces the next one, so thirty panes do not each retry on their own.
        let window = resuming ? rustAttachmentWindows.resuming : rustAttachmentWindows.other
        // The window decides whether a failed attempt is tried again. Finishing a replay that did
        // start needs its full time either way.
        let replayDeadline = ContinuousClock.now.advanced(by: window)
        let retryDeadline = singleAttempt ? ContinuousClock.now : replayDeadline
        var delay: Duration = .milliseconds(50)
        var pendingLaunch = launch
        while pendingStartDisposition == .attach {
            var opened: LocalRustTerminalConnection?
            do {
                let connection = try await backend.connect(selection, starting: pendingLaunch != nil)
                opened = connection
                guard pendingStartDisposition == .attach else { throw CancellationError() }
                if replay { try await connection.negotiateWorkspaceReplay() }
                guard pendingStartDisposition == .attach else { throw CancellationError() }

                let attemptedLaunch = pendingLaunch
                let cursor = resuming ? rustAppliedSequence : nil
                if resuming && cursor == nil { throw LocalRustTerminalError.replayGap }
                if attemptedLaunch != nil {
                    // The connection and negotiation above suspended, and a close can have removed the
                    // saved shell meanwhile. Nothing may start a shell it can no longer find.
                    guard try launchIsStillWanted(selection, on: backend) else { throw CancellationError() }
                    launchSubmitted = true
                }
                try connection.beginWorkspace(sessionID: selection.sessionID, clientID: selection.clientID,
                    launch: attemptedLaunch, checkpoint: checkpoint, replay: replay, resumingAfter: cursor)

                // A submission that lost its response may already have started the shell.
                // Every further attempt attaches to this identifier without replaying the launch.
                pendingLaunch = nil
                let attachment = try await connection.workspaceAttachment(resuming: resuming)
                if resuming {
                    guard attachment.shellPID == rustShellPID else { throw LocalRustTerminalError.replayGap }
                    try await applyRustReplay(from: connection, before: replayDeadline)
                } else if replay && attachment.checkpoint == nil {
                    throw LocalRustTerminalError.incompatibleReplay
                }
                return .init(connection: connection, state: attachment, launched: launch != nil)
            } catch LocalRustTerminalError.missingSession where !replay && launch == nil && !triedLegacyFallback {
                // Raw and checkpoint sessions share identifiers, but a mismatched attach
                // opcode on the historical wire is indistinguishable from a missing ID.
                opened?.disconnect()
                triedLegacyFallback = true
                checkpoint.toggle()
            } catch {
                opened?.disconnect()
                // A service that is only slow to open its socket was sent nothing, so even a launch
                // can be repeated. Anything else is retried only where a saved shell can be rejoined.
                guard replay || Self.isServiceNotListening(error), pendingStartDisposition == .attach,
                      ContinuousClock.now < retryDeadline,
                      Self.canRetryRustAttachment(error, resuming: resuming) else { throw error }
                try await Task.sleep(for: delay)
                delay = min(.milliseconds(500), delay * 2)
            }
        }
        throw CancellationError()
    }

    /// A pane that was connected and is resuming may find its server briefly absent: a server that
    /// reloads its own launchd job leaves a gap in which the service does not exist. That is the
    /// restart, not a server that never was, so it is waited out like any other outage. A pane that
    /// never connected still treats a missing server as one.
    static func canRetryRustAttachment(_ error: Error, resuming: Bool) -> Bool {
        if resuming, case LocalRustTerminalError.missingServer = error { return true }
        return canRetryRustAttachment(error)
    }

    private static func canRetryRustAttachment(_ error: Error) -> Bool {
        switch error {
        case LocalRustTerminalError.disconnected, LocalRustTerminalError.frontendUnavailable,
             LocalRustTerminalError.restorePending, LocalRustTerminalError.serviceNotListening,
             SessionHostError.disconnected:
            return true
        default:
            return false
        }
    }

    private static func isServiceNotListening(_ error: Error) -> Bool {
        if case LocalRustTerminalError.serviceNotListening = error { return true }
        return false
    }

    /// Only a reattach to a shell this app already owns runs by itself. Replacing a shell, or taking
    /// control from another client, stays a decision for the person.
    /// Returns whether the pane is now waiting, so its notice can say so.
    @discardableResult
    private func waitForServerThenReattach(toleratingMissingServer: Bool) -> Bool {
        guard let workspace = rustWorkspace, pendingStartDisposition == .attach else { return false }
        if autoReattachTask != nil { return true }
        let route: LocalRustWorkspaceBackend.HandoffRoute?
        let waitedSelection: LocalRustWorkspaceBackend.Selection
        do {
            guard let selection = try workspace.backend.selection(paneID: workspace.paneID) else { return false }
            route = selection.route
            waitedSelection = selection
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                .trace("The saved shell could not be read to wait for its server: \(error.localizedDescription, privacy: .public)")
            return false
        }
        rustRecovery?.isWaitingForServer = true
        waitToleratesMissingServer = toleratingMissingServer
        let backend = workspace.backend
        autoReattachTask = ReattachWait(Task { @MainActor [weak self] in
            do {
                try await backend.waitUntilServerReachable(route: route, toleratingMissingServer: toleratingMissingServer)
            } catch is CancellationError {
                return
            } catch {
                self?.waitForServerEnded(with: error)
                return
            }
            // The pause is slept without holding the pane, so releasing it during the pause ends it.
            guard let pause = self?.pauseBeforeAutomaticReattach() else { return }
            if pause > .zero {
                let sleep = Task { try await Task.sleep(for: pause) }
                self?.reattachGapSleep = sleep
                _ = await withTaskCancellationHandler { await sleep.result } onCancel: { sleep.cancel() }
            }
            guard !Task.isCancelled else { return }
            self?.reattachAfterServerReturned(expecting: waitedSelection)
        })
        return true
    }

    private func resetAutomaticReattachBackoff() {
        consecutiveAutomaticReattaches = 0
        lastAutomaticReattach = nil
        // A person asking to reconnect now should not sit out a pause that was meant for a loop.
        reattachGapSleep?.cancel()
    }

    /// Stops waiting for a close that is about to start, keeping what a failed close needs to carry on.
    private func suspendAutomaticReattach() {
        guard autoReattachTask != nil, let workspace = rustWorkspace else { return }
        let selection: LocalRustWorkspaceBackend.Selection?
        do { selection = try workspace.backend.selection(paneID: workspace.paneID) }
        catch {
            // Without the saved shell there is nothing a failed close could safely resume.
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                .trace("The saved shell could not be read to suspend waiting: \(error.localizedDescription, privacy: .public)")
            cancelAutomaticReattach()
            return
        }
        guard let selection else { cancelAutomaticReattach(); return }
        let launch = launchAwaitingServer
        autoReattachTask?.task.cancel()
        autoReattachTask = nil
        reattachGapSleep?.cancel()
        rustRecovery?.isWaitingForServer = false
        launchAwaitingServer = launch
        suspendedWait = (selection, waitToleratesMissingServer)
    }

    /// The close failed and the pane is still there. If its saved shell is as it was, the wait the
    /// close interrupted carries on, with the same pending launch.
    public func resumeAutomaticRecoveryAfterFailedStop() {
        guard let (selection, tolerates) = suspendedWait, let workspace = rustWorkspace else { return }
        suspendedWait = nil
        do {
            guard try workspace.backend.selection(paneID: workspace.paneID) == selection else {
                launchAwaitingServer = nil
                return
            }
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                .trace("The saved shell could not be read to resume waiting: \(error.localizedDescription, privacy: .public)")
            launchAwaitingServer = nil
            return
        }
        waitForServerThenReattach(toleratingMissingServer: tolerates)
    }

    private func cancelAutomaticReattach() {
        suspendedWait = nil
        autoReattachTask?.task.cancel()
        autoReattachTask = nil
        reattachGapSleep?.cancel()
        launchAwaitingServer = nil
        rustRecovery?.isWaitingForServer = false
    }

    private func waitForServerEnded(with error: Error) {
        guard !Task.isCancelled, pendingStartDisposition == .attach else { return }
        autoReattachTask = nil
        rustRecovery?.isWaitingForServer = false
        rustAttachmentFailed(error)
    }

    /// How long to hold off after the server answers: a random spread so panes woken together do
    /// not attach in the same instant, plus whatever is left of this pane's backoff.
    private func pauseBeforeAutomaticReattach() -> Duration {
        var pause = Duration.zero
        if maximumReattachJitter > .zero {
            let parts = maximumReattachJitter.components
            let nanoseconds = parts.seconds * 1_000_000_000 + parts.attoseconds / 1_000_000_000
            pause += .nanoseconds(Int64.random(in: 0...nanoseconds))
        }
        if let last = lastAutomaticReattach {
            var gap = automaticReattachInterval
            for _ in 1..<max(1, consecutiveAutomaticReattaches) where gap < maximumAutomaticReattachInterval { gap *= 2 }
            let remaining = min(gap, maximumAutomaticReattachInterval) - (ContinuousClock.now - last)
            if remaining > .zero { pause += remaining }
        }
        return pause
    }

    /// `expecting` is the saved shell the wait began for. If the pane was closed or its shell
    /// replaced while it waited, nothing is started on its behalf.
    private func reattachAfterServerReturned(expecting waited: LocalRustWorkspaceBackend.Selection) {
        autoReattachTask = nil
        rustRecovery?.isWaitingForServer = false
        guard pendingStartDisposition == .attach, persistentStartTask == nil, let workspace = rustWorkspace else {
            launchAwaitingServer = nil
            return
        }
        do {
            guard try workspace.backend.selection(paneID: workspace.paneID) == waited else {
                launchAwaitingServer = nil
                return
            }
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                .trace("The saved shell could not be checked before reconnecting: \(error.localizedDescription, privacy: .public)")
            launchAwaitingServer = nil
            return
        }
        lastAutomaticReattach = ContinuousClock.now
        consecutiveAutomaticReattaches += 1
        if let pending = launchAwaitingServer {
            startRustAttachment(selection: pending.selection, launch: pending.launch,
                                startupFailure: pending.startupFailure, runInitialCommand: pending.runInitialCommand,
                                singleAttempt: true)
            return
        }
        do { try startRustWorkspace(.reattach, singleAttempt: true) } catch { rustAttachmentFailed(error) }
    }

    private func importRustAttachment(_ attachment: LocalRustTerminalConnection.WorkspaceAttachment,
                                      from connection: LocalRustTerminalConnection,
                                      launch: LocalRustTerminalConnection.WorkspaceLaunch?, replay: Bool) throws {
        if let checkpoint = attachment.checkpoint {
            try terminal.importWezTermCheckpoint(
                checkpoint.bytes, expectedSequence: checkpoint.sequence, adoptingServerGeometry: true
            )
            try connection.acknowledgeWorkspaceCheckpoint(sequence: checkpoint.sequence)
        } else if let launch {
            terminal.getTerminal().resetToInitialState()
            terminal.applyTerminalGeometry(columns: launch.columns, rows: launch.rows)
            try terminal.invalidateAfterCheckpointImport()
        }
        rustCheckpointAttached = attachment.checkpoint != nil
        rustAppliedSequence = replay ? attachment.checkpoint?.sequence : nil
        terminal.sendsTerminalResponses = !rustCheckpointAttached
        terminal.apply(runtimeConfiguration: runtimeConfiguration)
        remoteGeneration = UUID()
        remoteSequence = 0
        remoteReplayBuffer.removeAll(keepingCapacity: true)
        remoteReplayHead = 0
        remoteReplayBytes = 0
    }

    private func applyRustReplay(from connection: LocalRustTerminalConnection,
                                 before deadline: ContinuousClock.Instant) async throws {
        while pendingStartDisposition == .attach {
            guard ContinuousClock.now < deadline else { throw LocalRustTerminalError.frontendUnavailable }
            switch try await connection.nextWorkspaceEvent() {
            case .sequenced(let sequence, let event):
                guard pendingStartDisposition == .attach else { throw CancellationError() }
                try applySequencedRustEvent(sequence, event: event)
            case .replayComplete(let sequence):
                guard pendingStartDisposition == .attach else { throw CancellationError() }
                guard sequence == rustAppliedSequence else { throw LocalRustTerminalError.replayGap }
                try connection.acknowledgeWorkspaceCheckpoint(sequence: sequence)
                return
            default:
                throw LocalRustTerminalError.invalidMessage
            }
        }
        throw CancellationError()
    }

    private static func readRustEvents(_ connection: LocalRustTerminalConnection,
                                       session: @escaping @MainActor () -> SwiftTermTerminalSession?) async {
        do {
            while !Task.isCancelled {
                let event = try await connection.nextWorkspaceEvent()
                guard let session = session(), session.rustConnection === connection else { return }
                try session.handleRustEvent(event)
            }
        } catch {
            guard !Task.isCancelled, let session = session(), session.rustConnection === connection else { return }
            session.handleRustDisconnect(error)
        }
    }

    private func handleRustDisconnect(_ error: Error) {
        guard let selection = rustSelection, selection.route != nil, rustAppliedSequence != nil,
              Self.canRetryRustAttachment(error) else {
            rustAttachmentFailed(error)
            return
        }
        // The screen and Companion bridge remain on the same run. A write that lost
        // its connection is never moved to the replacement stream.
        if rustConnection?.disconnectWithUnacknowledgedInput() == true {
            if !rustInputDeliveryUncertain { rustUncertainShellPID = rustShellPID }
            rustInputDeliveryUncertain = true
        }
        // The pane's own notice waits out a quick restart, so it is told once, as the outage
        // starts, and decides for itself whether the pane stays away long enough to show it.
        if rustReconnectGap.dropped() {
            // The attach that follows waits for the server on its own once its window passes.
            onEvent?(.transportInterrupted(LocalRustTerminalError.serverWaitingMessage))
        }
        rustConnection = nil
        rustReadTask = nil
        rustRequestedGeometry = nil
        updateRustInputAvailability()
        startRustAttachment(selection: selection, resuming: true)
    }

    private func applySequencedRustEvent(_ sequence: UInt64, event: LocalRustTerminalConnection.SequencedEvent) throws {
        guard let previous = rustAppliedSequence, previous < UInt64.max, sequence == previous + 1 else {
            throw LocalRustTerminalError.replayGap
        }
        switch event {
        case .output(let data):
            terminal.dataReceived(slice: [UInt8](data)[...])
        case .geometry(let columns, let rows, let pixels):
            try applyRustGeometry(columns: columns, rows: rows, cellPixels: pixels)
        }
        rustAppliedSequence = sequence
    }

    private func handleRustEvent(_ event: LocalRustTerminalConnection.WorkspaceEvent) throws {
        rustAppliesLiveEvent = true
        defer { rustAppliesLiveEvent = false }
        switch event {
        case .sequenced(let sequence, let event):
            try applySequencedRustEvent(sequence, event: event)
        case .replayComplete:
            throw LocalRustTerminalError.invalidMessage
        case .output(let data):
            guard rustAppliedSequence == nil else { throw LocalRustTerminalError.invalidMessage }
            terminal.dataReceived(slice: [UInt8](data)[...])
        case .geometry(let columns, let rows, let pixels):
            guard rustAppliedSequence == nil else { throw LocalRustTerminalError.invalidMessage }
            try applyRustGeometry(columns: columns, rows: rows, cellPixels: pixels)
        case .control(let controller, let rejected):
            // Keys held for a rejected request are never sent, even if control is back here by now.
            if rejected { heldRustKeys.drop() }
            applyRustController(controller)
            if rejected {
                onEvent?(.runtimeNotice("Terminal control changed before the request was accepted."))
            }
        }
    }

    private func applyRustGeometry(columns: Int, rows: Int, cellPixels: LocalRustTerminalConnection.CellPixels?) throws {
        guard (cellPixels != nil) == rustCheckpointAttached else { throw LocalRustTerminalError.invalidMessage }
        if let cellPixels {
            let scale = terminal.imageRenderingGeometry.displayScale
            let width = CGFloat(cellPixels.width) / scale
            let height = CGFloat(cellPixels.height) / scale
            terminal.authoritativeImageGeometry = TerminalImageGeometry(
                cellSize: CGSize(width: width, height: height),
                viewportSize: CGSize(width: width * CGFloat(columns), height: height * CGFloat(rows)),
                displayScale: scale
            )
        }
        terminal.applyTerminalGeometry(columns: columns, rows: rows)
        recordRemoteGeometry(columns: columns, rows: rows)
    }

    private func applyRustController(_ controller: LocalRustTerminalConnection.Controller) {
        let previouslyControlled = rustMaySendInput
        let previousRevision = rustController?.revision
        rustController = controller
        rustRecovery?.action = rustMaySendInput ? nil : .takeControl
        updateRustInputAvailability()
        if rustMaySendInput && !previouslyControlled {
            rustRequestedGeometry = nil
            resizeRustToFit()
        }
        if heldRustKeys.isHolding {
            if rustMaySendInput && terminal.acceptsUserInput {
                for event in heldRustKeys.release() { terminal.replayKeyEvent(event) }
            } else if controller.revision != previousRevision {
                // Control moved elsewhere, so the request is stale.
                heldRustKeys.drop()
            }
            // The same revision only reports a change of connection, not an answer: keep waiting.
        }
    }

    private var rustCellPixels: LocalRustTerminalConnection.CellPixels {
        let metrics = terminal.imageRenderingGeometry
        return LocalRustTerminalConnection.CellPixels(
            width: UInt16(clamping: max(1, Int((metrics.cellSize.width * metrics.displayScale).rounded()))),
            height: UInt16(clamping: max(1, Int((metrics.cellSize.height * metrics.displayScale).rounded())))
        )
    }

    private func resizeRustToFit() {
        guard !remoteControllerActive else { return }
        let fitted = terminal.fittedTerminalGeometry()
        resizeRustProcess(columns: fitted.columns, rows: fitted.rows)
    }

    private func resizeRustProcess(columns: Int, rows: Int) {
        guard rustMaySendInput, let rustConnection else { return }
        let fitted = SessionHostGeometry.fit(columns: columns, rows: rows)
        let cellPixels = rustCheckpointAttached ? rustCellPixels : nil
        let requested = RustGeometry(columns: fitted.columns, rows: fitted.rows, cellPixels: cellPixels)
        guard requested != rustRequestedGeometry else { return }
        rustRequestedGeometry = requested
        rustConnection.resize(columns: fitted.columns, rows: fitted.rows, cellPixels: cellPixels)
    }

    private func updateRustInputAvailability() {
        terminal.acceptsUserInput = isRunning && !isStarting && rustMaySendInput && !remoteControllerActive
            && !legacyMigrationInputFenced
        terminal.automaticallyResizesTerminal = !remoteControllerActive && rustMaySendInput
    }

    private func rustAttachmentFailed(_ error: Error) {
        // The same gap rule applies as on a reattach: a blip is not worth a warning, an outage is.
        // A session the server no longer has took its shell with it, however quickly that was found.
        let shellGone: Bool
        if case LocalRustTerminalError.missingSession = error { shellGone = true } else { shellGone = false }
        let uncertainInput = rustInputDeliveryUncertain && UncertainInput.isWorthSaying(
            shellChanged: shellGone,
            gapWasNoticeable: rustReconnectGap.isNoticeable(grace: reconnectNoticeGrace, whenNeverDropped: true))
        closeRustAttachment()
        var waiting = false
        switch error {
        case LocalRustTerminalError.missingServer, LocalRustTerminalError.missingSession:
            rustRecovery?.action = .startNewShell
        case LocalRustTerminalError.sessionEnded(let message):
            rustRecovery?.action = .startNewShell
            emitTermination(exitCode: nil, explanation: message)
            return
        default:
            rustRecovery?.action = .reattach
            if Self.canRetryRustAttachment(error, resuming: false) {
                waiting = waitForServerThenReattach(toleratingMissingServer: false)
            }
        }
        let description = waiting ? LocalRustTerminalError.serverWaitingMessage : error.localizedDescription
        let message = uncertainInput ? description + " " + UncertainInput.message : description
        if waiting {
            // The pane is not ended: reporting a failure would leave a banner that only a dismissal
            // clears and tell Companion the session is over. An interruption clears on attach.
            onEvent?(.transportInterrupted(message))
            return
        }
        onEvent?(.failed(TerminalSessionFailure(message: message)))
    }

    private func closeRustAttachment(keepingOutage: Bool = false) {
        heldRustKeys.drop()
        stopWorkingDirectoryPolling()
        connectionLabelTask?.cancel()
        connectionLabelTask = nil
        rustConnection?.disconnect()
        rustConnection = nil
        rustReadTask?.cancel()
        rustReadTask = nil
        rustShellPID = nil
        rustController = nil
        rustSelection = nil
        rustAppliedSequence = nil
        deferredRustStartupToken = nil
        rustCheckpointAttached = false
        if !keepingOutage {
            rustInputDeliveryUncertain = false
            rustReconnectGap = RustReconnectGap()
        }
        rustRequestedGeometry = nil
        isRunning = false
        updateRustInputAvailability()
    }

    private func stopRustWorkspace(_ workspace: RustWorkspace,
                                   observed: LocalRustTerminalConnection.Controller? = nil) {
        Task { @MainActor in
            do { try await workspace.backend.stopExisting(paneID: workspace.paneID, observed: observed) }
            catch {
                Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                    .error("Could not stop Rust terminal: \(error.localizedDescription, privacy: .public)")
                self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
            }
        }
    }
    #endif

    func attachPersistentConnection(_ connection: PersistentTerminalConnection,
                                            startupFailure: TerminalSessionFailure?) throws {
        var startupFailure = startupFailure
        persistentConnection = connection
        hostSequence = connection.attachment.sequence ?? 0
        requestedHostGeometry = nil
        requestedImageGeometry = nil
        try applyAuthoritativeImageGeometry(connection.attachment.imageGeometry)
        if let checkpoint = connection.attachment.bytes { try terminal.getTerminal().importCheckpoint(checkpoint) }
        recordRemoteGeometry(columns: terminal.getTerminal().cols, rows: terminal.getTerminal().rows)
        terminal.needsDisplay = true
        terminal.onPersistentInput = { [weak self] bytes in
            guard let self else { return }
            do { try self.sendProcessInput(bytes) }
            catch { self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription))) }
        }
        terminal.onPersistentImageGeometryChanged = { [weak self] in
            guard let self, let connection = self.persistentConnection else { return }
            do {
                try connection.send(.init(kind: "configure", generation: connection.attachment.generation,
                    scrollbackLines: min(self.runtimeConfiguration.scrollbackLines, 100_000),
                    imageGeometry: self.imageHostGeometry))
            } catch { self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription))) }
        }
        terminal.onPersistentResizeRequest = { [weak self] columns, rows in
            guard let self else { return }
            guard !self.remoteControllerActive else { return }
            do { try self.resizePersistentProcess(columns: columns, rows: rows) }
            catch { self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription))) }
        }
        terminal.onPersistentResize = { [weak self] columns, rows in self?.recordRemoteGeometry(columns: columns, rows: rows) }
        // Checkpoints include the old emulator options and dimensions. Reapply the
        // current preferences, then explicitly fit both emulators to the native view.
        terminal.apply(runtimeConfiguration: runtimeConfiguration)
        try connection.send(.init(kind: "configure", generation: connection.attachment.generation, scrollbackLines: min(runtimeConfiguration.scrollbackLines, 100_000), imageGeometry: imageHostGeometry))
        terminal.resizeToFit()
        if !remoteControllerActive {
            let fitted = terminal.fittedTerminalGeometry()
            try resizePersistentProcess(columns: fitted.columns, rows: fitted.rows)
        }
        connection.onMessage = { [weak self] message in self?.handleHostMessage(message) }
        connection.onFailure = { [weak self] error in
            guard let self else { return }
            self.stopWorkingDirectoryPolling()
            self.isRunning = false
            #if DEBUG || MYTERM_RUST_WORKSPACES
            if self.migratedLegacyWorkspace != nil {
                self.persistentConnection = nil
                self.restoreLegacyWorkspaceRecovery()
            }
            #endif
            self.onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
        }
        if !connection.createdHost {
            // Reattaching resumes the same process, never an agent resume command.
            startupToken = nil
            startupFailure = nil
        }
        isRunning = true
        if let pending = connection.attachment.pendingActivities, !pending.isEmpty {
            for activity in pending { onEvent?(.restoredAgentActivity(activity)) }
        } else if let activity = connection.attachment.activity {
            onEvent?(.restoredAgentActivity(activity))
        }
        if connection.createdHost, connection.attachment.text == startupToken,
           startupToken != nil {
            startupToken = nil
        }
        connection.beginReading()
        if let omitted = connection.attachment.omittedScrollbackLines, omitted > 0 {
            onEvent?(.runtimeNotice("Reattached to the running terminal with its most recent history. \(omitted) older lines were omitted from this view to keep the checkpoint bounded; the host retains its configured history."))
        }
        if connection.createdHost, configuration.restoredOutput?.isEmpty == false {
            onEvent?(.runtimeNotice("The previous terminal host is unavailable. A new shell was started; saved output is a preview of the previous process. Any saved agent conversation is resumed separately."))
        }
        try finishStartup(startupFailure: startupFailure)
        if connection.createdHost, configuration.initialCommand == nil {
            onEvent?(.idleShellStarted)
        }
    }

    private func receiveShellReadiness(_ token: String) {
        guard isRunning, startupToken == token else { return }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil, rustConnection == nil {
            deferredRustStartupToken = token
            return
        }
        #endif
        startupReadinessTimer?.invalidate()
        startupReadinessTimer = nil
        startupToken = nil
        let sent = sendInitialCommand()
        fallbackResume.shellReady()
        #if DEBUG || MYTERM_RUST_WORKSPACES
        typeFallbackResumeIfReady()
        #endif
        if startupCommandOverdue {
            startupCommandOverdue = false
            if sent { onEvent?(.initialCommandSentAfterDelay) }
        }
    }

    private func finishStartup(startupFailure: TerminalSessionFailure?, runInitialCommand: Bool = true) throws {
        guard attachedShellPID != nil || terminal.process.running else {
            let failure = TerminalSessionFailure(message: "The terminal process could not start.")
            onEvent?(.failed(failure))
            throw failure
        }
        isRunning = true
        if let startupFailure {
            if runInitialCommand, configuration.initialCommand != nil {
                onEvent?(.initialCommandFailed(startupFailure))
            } else {
                onEvent?(.runtimeOperationFailed(startupFailure))
            }
        } else if runInitialCommand, startupToken == nil, persistentConnection?.createdHost != false {
            sendInitialCommand()
        } else if startupToken != nil {
            // The token stays live past the grace period. Many shells start at once after a login,
            // and a shell that is only slow must still receive its command. Readiness is signalled
            // as its first prompt opens, so the user has not had a prompt to type at before then.
            let timer = Timer(timeInterval: startupReadinessGracePeriod, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, self.startupToken != nil else { return }
                    self.startupReadinessTimer = nil
                    self.startupCommandOverdue = true
                    let command = self.configuration.initialCommand ?? self.fallbackResume.command ?? ""
                    self.onEvent?(.runtimeNotice(
                        "Shell startup is taking longer than usual. The saved command will run when the shell is ready. If the prompt appears and it does not run, run it manually: \(command)"
                    ))
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            startupReadinessTimer = timer
        }
        workingDirectoryPoller = ProcessWorkingDirectoryPoller(
            processID: attachedShellPID ?? terminal.process.shellPid,
            provider: MacOSProcessWorkingDirectoryProvider(),
            onDirectoryChanged: { [weak self] directory in
                Task { @MainActor [weak self] in
                    self?.emitWorkingDirectoryChanged(directory)
                }
            }
        )
        workingDirectoryPoller?.start(initialDirectory: configuration.workingDirectory)
        startForegroundProcessPolling()
    }

    @discardableResult
    private func sendInitialCommand() -> Bool {
        guard let command = configuration.initialCommand, !command.isEmpty else { return false }
        let cleanup = configuration.shell.lastPathComponent == "bash" ? " _myterm_finish_startup 2>/dev/null; " : ""
        let input = cleanup + command + "\n"
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            do { try sendProcessInput(Data(input.utf8)) }
            catch {
                onEvent?(.initialCommandFailed(TerminalSessionFailure(message: error.localizedDescription)))
                return false
            }
            return true
        }
        #endif
        terminal.send(txt: input)
        return true
    }

    /// Asks the kernel who is in front of the shell, on the same cadence as the working directory.
    ///
    /// An agent that is killed never runs its SessionEnd hook, so the pane would keep saying it
    /// holds an agent. The shell coming back to the front is the one signal that survives a kill.
    private func startForegroundProcessPolling() {
        lastReportedForegroundProcessName = nil
        lastReportedForegroundProcessID = nil
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            startRustForegroundProcessPolling()
            return
        }
        #endif
        pollForegroundProcess()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollForegroundProcess() }
        }
        RunLoop.main.add(timer, forMode: .common)
        foregroundProcessTimer = timer
    }

    private func pollForegroundProcess() {
        guard isRunning else { return }
        reportForegroundProcess(name: activeForegroundProcessName, processID: nil)
    }

    private func reportForegroundProcess(name: String?, processID: pid_t?) {
        guard name != lastReportedForegroundProcessName || processID != lastReportedForegroundProcessID else { return }
        lastReportedForegroundProcessName = name
        lastReportedForegroundProcessID = processID
        onEvent?(.foregroundProcessChanged(name))
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    /// The Rust-backed pane's lookup runs off the main thread; only the snapshot of the pane's state
    /// and the change delivery come back here.
    private func startRustForegroundProcessPolling() {
        foregroundProcessPoller?.stop()
        let poller = ForegroundProcessPoller<pid_t>(
            snapshot: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning, self.rustWorkspace != nil else { return nil }
                    return self.rustShellPID
                }
            },
            lookup: { shellPID in
                Self.rustForegroundProcess(shellPID: shellPID)
                    .map { ForegroundProcessSample(name: $0.name, pid: $0.pid) } ?? .none
            },
            onChange: { [weak self] sample in
                MainActor.assumeIsolated {
                    guard let self, self.isRunning else { return }
                    self.reportForegroundProcess(name: sample.name, processID: sample.pid)
                }
            }
        )
        foregroundProcessPoller = poller
        poller.start()
    }
    #endif

    public func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else {
            onEvent?(.failed(TerminalSessionFailure(message: "Terminal dimensions must be positive.")))
            return
        }

        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            resizeRustProcess(columns: columns, rows: rows)
            return
        }
        #endif
        if persistentConnection != nil {
            do { try resizePersistentProcess(columns: columns, rows: rows) }
            catch { onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription))) }
            return
        }

        terminal.getTerminal().resize(cols: columns, rows: rows)
        terminal.sizeChanged(source: terminal, newCols: columns, newRows: rows)
        terminal.needsDisplay = true
        recordRemoteGeometry(columns: terminal.getTerminal().cols, rows: terminal.getTerminal().rows)
    }

    public func focus() {
        terminal.focusWhenPossible()
    }

    public func showFind() {
        terminal.showFindBar()
    }

    public func revealMatch(_ text: String, occurrenceFromEnd: Int) {
        terminal.revealMatch(text, occurrenceFromEnd: occurrenceFromEnd)
    }

    public func terminate() {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        cancelAutomaticReattach()
        #endif
        if persistentStartTask != nil {
            pendingStartDisposition = .stop
            terminal.setConnectionPending(false)
            return
        }
        stopWorkingDirectoryPolling()
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if let rustWorkspace {
            let observed = rustController
            closeRustAttachment()
            stopRustWorkspace(rustWorkspace, observed: observed)
            return
        }
        #endif
        if let connection = persistentConnection {
            persistentConnection = nil
            isRunning = false
            Task { @MainActor in
                do { try await connection.stop() }
                catch {
                    if let identifier = configuration.continuityIdentifier, let directory = configuration.continuityDirectory {
                        await stopPersistentHost(identifier: identifier, directory: directory)
                    } else { onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription))) }
                }
            }
            return
        }
        if let identifier = configuration.continuityIdentifier, let directory = configuration.continuityDirectory {
            Task { await stopPersistentHost(identifier: identifier, directory: directory) }
            return
        }
        guard isRunning else { return }
        let foregroundProcessGroup = tcgetpgrp(terminal.process.childfd)
        let shellProcessGroup = getpgid(terminal.process.shellPid)
        if foregroundProcessGroup > 0,
           shellProcessGroup > 0,
           foregroundProcessGroup != shellProcessGroup {
            _ = kill(-foregroundProcessGroup, SIGHUP)
        }
        terminal.terminate()
    }

    public func detach() {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        cancelAutomaticReattach()
        #endif
        if persistentStartTask != nil {
            if pendingStartDisposition != .stop { pendingStartDisposition = .detach }
            terminal.setConnectionPending(false)
            return
        }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            closeRustAttachment()
            return
        }
        #endif
        guard let connection = persistentConnection else {
            if configuration.continuityIdentifier == nil { terminate() }
            return
        }
        stopWorkingDirectoryPolling()
        startupReadinessTimer?.invalidate()
        startupReadinessTimer = nil
        connection.closeConnection()
        persistentConnection = nil
        isRunning = false
    }

    private func stopPersistentHost(identifier: UUID, directory: URL) async {
        let result = await PersistentTerminalConnection.stopExistingAsync(identifier: identifier, namespace: directory,
            environment: configuration.environment, helperURL: configuration.continuityHelperURL)
        if case .failure(let error) = result {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                .error("Could not stop persistent terminal: \(error.localizedDescription, privacy: .public)")
            onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
        }
    }

    public func insertLocalText(_ text: String) throws {
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard terminal.acceptsUserInput else { throw TerminalRemoteSessionError.unavailable }
        try sendProcessInput(try terminal.pasteBytes(for: text))
    }

    private func sendProcessInput(_ bytes: Data) throws {
        // AppKit may commit empty text (for example a paste without a text value).
        // It is a no-op, not a terminal protocol message.
        guard !bytes.isEmpty else { return }
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard !legacyMigrationInputFenced else { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        terminalInputRevision &+= 1
        let submissionTime = bytes.count == 1 && (bytes.first == 13 || bytes.first == 10)
            ? Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 : nil
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            guard rustMaySendInput, let rustConnection else { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
            guard rustConnection.sendInput([UInt8](bytes)[...]) else { throw LocalRustTerminalError.inputQueueFull }
            if let submissionTime { lastTerminalSubmission = (terminalInputRevision, submissionTime) }
            return
        }
        #endif
        if let connection = persistentConnection {
            try connection.send(.init(kind: "input", bytes: bytes, generation: connection.attachment.generation))
        } else {
            terminal.process.send(data: [UInt8](bytes)[...])
        }
        if let submissionTime { lastTerminalSubmission = (terminalInputRevision, submissionTime) }
    }

    private func applyAuthoritativeImageGeometry(_ geometry: SessionHostImageGeometry?) throws {
        guard let geometry else { throw SessionHostError.incompatibleVersion }
        guard geometry.isValid else { throw SessionHostError.invalidFrame }
        terminal.authoritativeImageGeometry = TerminalImageGeometry(
            cellSize: CGSize(width: geometry.cellWidth, height: geometry.cellHeight),
            viewportSize: CGSize(width: geometry.viewportWidth, height: geometry.viewportHeight),
            displayScale: geometry.displayScale)
    }

    private var imageHostGeometry: SessionHostImageGeometry {
        let metrics = terminal.imageRenderingGeometry
        return SessionHostImageGeometry(cellWidth: metrics.cellSize.width, cellHeight: metrics.cellSize.height,
            viewportWidth: metrics.viewportSize.width, viewportHeight: metrics.viewportSize.height,
            displayScale: metrics.displayScale)
    }

    private func resizePersistentProcess(columns: Int, rows: Int) throws {
        guard let connection = persistentConnection else { return }
        let fitted = SessionHostGeometry.fit(columns: columns, rows: rows)
        if fitted.columns != columns || fitted.rows != rows {
            if !reportedGeometryLimit {
                reportedGeometryLimit = true
                onEvent?(.runtimeNotice("This terminal viewport was limited to \(fitted.columns) columns by \(fitted.rows) rows so it can be restored safely. Increase the font size or reduce the pane size to use fewer cells."))
            }
        } else { reportedGeometryLimit = false }
        let requested = RequestedHostGeometry(columns: fitted.columns, rows: fitted.rows)
        let imageGeometry = imageHostGeometry
        guard requested != requestedHostGeometry || imageGeometry != requestedImageGeometry else { return }
        if requestedHostGeometry == nil, imageGeometry == requestedImageGeometry,
           terminal.getTerminal().cols == fitted.columns, terminal.getTerminal().rows == fitted.rows { return }
        try connection.send(.init(kind: "resize", columns: fitted.columns, rows: fitted.rows,
                                  generation: connection.attachment.generation, imageGeometry: imageGeometry))
        requestedHostGeometry = requested
        requestedImageGeometry = imageGeometry
    }

    private func handleHostMessage(_ message: SessionHostMessage) {
        switch message.kind {
        case "output", "geometry":
            guard message.generation == persistentConnection?.attachment.generation,
                  message.sequence == hostSequence + 1 else {
                persistentConnection?.closeConnection()
                isRunning = false
                onEvent?(.failed(TerminalSessionFailure(message: "The terminal host stream lost its output order. Reattach before continuing.")))
                return
            }
            do { try applyAuthoritativeImageGeometry(message.imageGeometry) }
            catch {
                persistentConnection?.closeConnection()
                isRunning = false
                onEvent?(.failed(TerminalSessionFailure(message: "The terminal host sent invalid image geometry.")))
                return
            }
            hostSequence += 1
            if message.kind == "geometry" {
                guard let columns = message.columns, let rows = message.rows,
                      (2...1_024).contains(columns), (1...1_024).contains(rows),
                      columns * rows <= SessionHostGeometry.maximumCellsPerBuffer else {
                    onEvent?(.failed(TerminalSessionFailure(message: "The terminal host sent invalid geometry.")))
                    return
                }
                if let checkpoint = message.bytes {
                    do {
                        try terminal.getTerminal().importCheckpoint(checkpoint)
                        guard terminal.getTerminal().cols == columns, terminal.getTerminal().rows == rows else {
                            throw SessionHostError.invalidFrame
                        }
                        try terminal.invalidateAfterCheckpointImport()
                        // An authoritative checkpoint replaces the rendering baseline, not
                        // the process. Remote viewers use generation mismatch to resync.
                        remoteGeneration = UUID()
                        remoteSequence = 0
                        remoteReplayBuffer.removeAll(keepingCapacity: true)
                        remoteReplayHead = 0
                        remoteReplayBytes = 0
                    } catch {
                        persistentConnection?.closeConnection()
                        isRunning = false
                        onEvent?(.failed(TerminalSessionFailure(message: error.localizedDescription)))
                        return
                    }
                } else { terminal.applyTerminalGeometry(columns: columns, rows: rows) }
                if requestedHostGeometry == RequestedHostGeometry(columns: columns, rows: rows) {
                    requestedHostGeometry = nil
                }
                recordRemoteGeometry(columns: columns, rows: rows)
                return
            }
            guard let bytes = message.bytes else { return }
            terminal.dataReceived(slice: [UInt8](bytes)[...])
        case "foreground":
            persistentForegroundProcessName = message.text
            terminal.persistentShellIsForeground = message.text == nil
        case "exited":
            persistentConnection?.closeConnection()
            persistentConnection = nil
            emitTermination(exitCode: message.exitCode, explanation: message.text)
        case "error": onEvent?(.failed(TerminalSessionFailure(message: message.text ?? "Terminal host error.")))
        case "inputError": onEvent?(.runtimeOperationFailed(TerminalSessionFailure(message: message.text ?? "The terminal could not accept this input.")))
        default: onEvent?(.failed(TerminalSessionFailure(message: "Unexpected terminal host message.")))
        }
    }

    public func apply(runtimeConfiguration: TerminalRuntimeConfiguration) {
        self.runtimeConfiguration = runtimeConfiguration
        terminal.apply(runtimeConfiguration: runtimeConfiguration)
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil { resizeRustToFit() }
        #endif
        if let connection = persistentConnection {
            do { try connection.send(.init(kind: "configure", generation: connection.attachment.generation, scrollbackLines: min(runtimeConfiguration.scrollbackLines, 100_000), imageGeometry: imageHostGeometry)) }
            catch { onEvent?(.runtimeOperationFailed(TerminalSessionFailure(message: error.localizedDescription))) }
        }
    }

    public func contentSnapshot(maximumCharacters: Int) -> String {
        terminal.renderedText(maximumCharacters: maximumCharacters)
    }

    public func searchableText(maximumCharacters: Int) -> String {
        terminal.searchableText(maximumCharacters: maximumCharacters)
    }

    public func setContentChangeHandler(_ handler: (@MainActor () -> Void)?) {
        contentChangeHandler = handler
    }

    public func setPaneActive(_ isActive: Bool) {
        terminal.setPaneActive(isActive)
    }

    public func setRemoteOutputHandler(_ handler: (@MainActor (TerminalRemoteOutput) -> Void)?) {
        remoteOutputHandler = handler
    }

    public func setRemoteGeometryHandler(_ handler: (@MainActor (TerminalRemoteGeometry) -> Void)?) {
        remoteGeometryHandler = handler
    }

    public func setRemoteCaptureEnabled(_ enabled: Bool) {
        guard remoteCaptureEnabled != enabled else { return }
        remoteCaptureEnabled = enabled
        if enabled {
            terminal.onRawOutput = { [weak self] bytes in
                self?.recordRemoteOutput(bytes)
            }
        } else {
            terminal.onRawOutput = nil
            remoteReplayBuffer.removeAll(keepingCapacity: false)
            remoteReplayHead = 0
            remoteReplayBytes = 0
        }
    }

    public func remoteCheckpoint() throws -> TerminalRemoteCheckpoint {
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        return TerminalRemoteCheckpoint(
            generation: remoteGeneration,
            sequence: remoteSequence,
            bytes: try terminal.getTerminal().exportCheckpoint()
        )
    }

    public func remoteReplay(after sequence: UInt64) throws -> [TerminalRemoteOutput] {
        guard sequence <= remoteSequence else { throw TerminalRemoteSessionError.staleGeneration }
        guard sequence < remoteSequence else { return [] }
        guard remoteCaptureEnabled,
              remoteReplayHead < remoteReplayBuffer.count,
              let first = remoteReplayBuffer[remoteReplayHead...].first,
              sequence >= first.sequence - 1 else {
            throw TerminalRemoteSessionError.replayGap
        }
        return remoteReplayBuffer[remoteReplayHead...].filter { $0.sequence > sequence }
    }

    public func sendRemoteInput(_ bytes: Data, generation: UUID) throws {
        guard generation == remoteGeneration else { throw TerminalRemoteSessionError.staleGeneration }
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard !bytes.isEmpty, bytes.count <= Self.maximumRemoteInputBytes else {
            throw TerminalRemoteSessionError.invalidInput
        }
        try sendProcessInput(bytes)
    }

    public func resizeRemotely(columns: Int, rows: Int, generation: UUID) throws {
        guard generation == remoteGeneration else { throw TerminalRemoteSessionError.staleGeneration }
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard (2...1_024).contains(columns), (1...1_024).contains(rows) else {
            throw TerminalRemoteSessionError.invalidInput
        }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil, !rustMaySendInput { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        #endif
        resize(columns: columns, rows: rows)
    }

    public func pasteRemoteImage(_ payload: RemoteTerminalImagePayload) throws {
        guard payload.generation == remoteGeneration else {
            throw TerminalRemoteSessionError.staleGeneration
        }
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard !legacyMigrationInputFenced else { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil, !rustMaySendInput { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        #endif
        switch payload.contentType {
        case .png:
            guard payload.bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) else {
                throw TerminalRemoteSessionError.invalidInput
            }
        case .jpeg:
            guard payload.bytes.starts(with: [0xFF, 0xD8, 0xFF]) else {
                throw TerminalRemoteSessionError.invalidInput
            }
        }
        guard let image = NSImage(data: payload.bytes), image.isValid else {
            throw TerminalRemoteSessionError.invalidInput
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.writeObjects([image]) else {
            throw TerminalRemoteSessionError.invalidInput
        }
        try sendProcessInput(Data([0x16]))
    }

    public func setRemoteControllerActive(_ active: Bool) {
        remoteControllerActive = active
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if rustWorkspace != nil {
            updateRustInputAvailability()
            terminal.setRemoteControlBanner(active: active, controllerName: remoteControllerName) { [weak self] in
                self?.remoteTakeControlHandler?()
            }
            if !active { resizeRustToFit() }
            return
        }
        #endif
        terminal.acceptsUserInput = !active && !isStarting && !legacyMigrationInputFenced
        terminal.automaticallyResizesTerminal = !active
        terminal.setRemoteControlBanner(active: active, controllerName: remoteControllerName) { [weak self] in
            self?.remoteTakeControlHandler?()
        }
        if !active {
            terminal.resizeToFit()
        }
    }

    public func setRemoteTakeControlHandler(_ handler: (@MainActor () -> Void)?) {
        remoteTakeControlHandler = handler
    }

    public func setRemoteControllerName(_ name: String?) {
        remoteControllerName = name
    }

    /// Take control automatically: a key typed while a Companion device controls this terminal.
    /// Returns true when the key is consumed. A key is let through only once this Mac has control,
    /// so it is sent once, and a key from an attempt that is not accepted is never sent (#139).
    private func takeControlForTypedKey(_ event: NSEvent) -> Bool {
        guard UserDefaults.standard.bool(forKey: AutomaticRemoteControl.settingKey) else { return false }
        let commandHeld = event.modifierFlags.contains(.command)
        guard !terminal.keyScrollsLocally(event) else { return false }
        if AutomaticRemoteControl.keyTakesControl(settingEnabled: true, anotherDeviceControls: remoteControllerActive,
                                                  commandHeld: commandHeld) {
            // This Mac grants its own lease at once.
            remoteTakeControlHandler?()
            if remoteControllerActive { return true }
        }
        #if DEBUG || MYTERM_RUST_WORKSPACES
        let ownerHasAnotherController = rustRecovery?.action == .takeControl || heldRustKeys.isHolding
        if rustWorkspace != nil,
           AutomaticRemoteControl.keyTakesControl(settingEnabled: true, anotherDeviceControls: ownerHasAnotherController,
                                                  commandHeld: commandHeld) {
            // The session owner answers later, so the key waits for that answer.
            if heldRustKeys.hold(event) == .requestControl {
                let attempt = heldRustKeys.attempt
                performRustRecoveryAction()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(5))
                    self?.expireRustTakeover(attempt: attempt)
                }
            }
            return true
        }
        #endif
        return false
    }

    /// A key release while a takeover is in flight waits with its press, so a program that
    /// reports key events never gets a press without its release.
    private func holdKeyReleaseForTakeover(_ event: NSEvent) -> Bool {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard heldRustKeys.elements.contains(where: { $0.type == .keyDown && $0.keyCode == event.keyCode })
        else { return false }
        // A full input makes room by giving up one of this key's repeats. With none to give up, the
        // press and everything after it for this key go too, so a grant never sends a press alone.
        let keyCode = event.keyCode
        if !heldRustKeys.hold(event, replacingLastWhere: { $0.type == .keyDown && $0.isARepeat && $0.keyCode == keyCode }) {
            heldRustKeys.removeAll(where: { $0.keyCode == keyCode })
        }
        return true
        #else
        return false
        #endif
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    /// The session owner did not answer in time. The keys are dropped, and Take control is offered
    /// again, because sending the request cleared it.
    private func expireRustTakeover(attempt: Int) {
        // Keys taken out to keep presses paired can leave nothing held, and Take control must still
        // come back.
        guard heldRustKeys.attempt == attempt else { return }
        heldRustKeys.drop()
        if !rustMaySendInput, rustController != nil, rustRecovery?.action == nil {
            rustRecovery?.action = .takeControl
        }
    }
    #endif

    private func emitTermination(exitCode: Int32?, explanation: String? = nil) {
        guard !didTerminate else { return }
        didTerminate = true
        stopWorkingDirectoryPolling()
        #if DEBUG || MYTERM_RUST_WORKSPACES
        connectionLabelTask?.cancel()
        connectionLabelTask = nil
        #endif
        isRunning = false
        if let explanation {
            // A raw status would replace the host's account of who stopped the shell and why.
            onEvent?(.failed(TerminalSessionFailure(message: explanation)))
            onEvent?(.processTerminated(exitCode: nil))
            return
        }
        if exitCode == nil {
            onEvent?(.failed(TerminalSessionFailure(message: "The terminal process ended before reporting an exit code.")))
        }
        onEvent?(.processTerminated(exitCode: exitCode))
    }

    private func emitWorkingDirectoryChanged(_ directory: URL) {
        guard isRunning, directory != lastReportedWorkingDirectory else { return }
        lastReportedWorkingDirectory = directory
        terminal.currentWorkingDirectory = directory
        workingDirectoryPoller?.updateCurrentDirectory(directory)
        onEvent?(.workingDirectoryChanged(directory))
    }

    private func stopWorkingDirectoryPolling() {
        startupReadinessTimer?.invalidate()
        startupReadinessTimer = nil
        startupToken = nil
        startupCommandOverdue = false
        workingDirectoryPoller?.stop()
        workingDirectoryPoller = nil
        foregroundProcessTimer?.invalidate()
        foregroundProcessTimer = nil
        foregroundProcessPoller?.stop()
        foregroundProcessPoller = nil
    }

    func recordRemoteOutput(_ bytes: Data) {
        guard remoteCaptureEnabled, !bytes.isEmpty else { return }
        remoteSequence &+= 1
        let output = TerminalRemoteOutput(
            generation: remoteGeneration,
            sequence: remoteSequence,
            bytes: bytes
        )
        remoteReplayBuffer.append(output)
        remoteReplayBytes += bytes.count
        while remoteReplayBytes > Self.maximumRemoteReplayBytes
                || remoteReplayBuffer.count - remoteReplayHead > Self.maximumRemoteReplayFrames {
            remoteReplayBytes -= remoteReplayBuffer[remoteReplayHead].bytes.count
            remoteReplayHead += 1
        }
        if remoteReplayHead > 1_024,
           remoteReplayHead * 2 > remoteReplayBuffer.count {
            remoteReplayBuffer.removeFirst(remoteReplayHead)
            remoteReplayHead = 0
        }
        remoteOutputHandler?(output)
    }

    func recordRemoteGeometry(columns: Int, rows: Int) {
        let geometry = TerminalRemoteGeometry(
            generation: remoteGeneration,
            columns: columns,
            rows: rows
        )
        guard geometry != remoteGeometry else { return }
        remoteGeometry = geometry
        remoteGeometryHandler?(geometry)
    }

    private static func processEnvironment(overrides: [String: String]) -> [String] {
        let values = processEnvironmentValues(overrides: overrides)
        return values.keys.sorted().compactMap { key in values[key].map { "\(key)=\($0)" } }
    }

    private static func processEnvironmentValues(overrides: [String: String]) -> [String: String] {
        var values = [String: String]()
        for entry in Terminal.getEnvironmentVariables(termName: "xterm-256color") {
            let pair = entry.split(separator: "=", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { continue }
            values[pair[0]] = pair[1]
        }
        values.merge(overrides) { _, override in override }
        return values
    }
}

@MainActor
final class MyTermLocalProcessTerminalView: LocalProcessTerminalView {
    var onPersistentInput: ((Data) -> Void)?
    var onPersistentResize: ((Int, Int) -> Void)?
    var onPersistentResizeRequest: ((Int, Int) -> Void)?
    var onPersistentImageGeometryChanged: (() -> Void)?
    var persistentShellIsForeground = true

    override func terminalResizeRequested(source: TerminalView, columns: Int, rows: Int) -> Bool {
        guard let onPersistentResizeRequest else { return false }
        onPersistentResizeRequest(columns, rows)
        return true
    }

    override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if let onPersistentInput { onPersistentInput(Data(data)) }
        else { super.send(source: source, data: data) }
    }

    override func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        if let onPersistentResize { onPersistentResize(newCols, newRows) }
        else { super.sizeChanged(source: source, newCols: newCols, newRows: newRows) }
    }
    var onOpenWebURL: ((URL) -> Void)?
    var onContentChanged: (() -> Void)?
    var onAgentActivity: ((AgentActivityReport) -> Void)?
    var onProgramStatus: ((ProgramStatusReport) -> Void)?
    /// Answers the OSC 7501 probe when `sendsTerminalResponses` is off, which a checkpoint-backed
    /// session needs: its host emulator answers other queries, but not this one.
    var onProgramStatusProbe: (() -> Void)?
    fileprivate var onShellActivity: ((ShellActivity) -> Void)?
    var onShellReady: ((String) -> Void)?
    var onRawOutput: ((Data) -> Void)?
    /// Take control automatically: asked first about each key. Returns true when it consumed it.
    var onKeyWithoutControl: ((NSEvent) -> Bool)?
    /// Take control automatically: asked first about each key release. Returns true when it held it.
    var onKeyUpWithoutControl: ((NSEvent) -> Bool)?
    /// Set when the shell is on another server: links are its own, so local files say nothing.
    var onRemoteLink: ((String) -> Bool)?
    /// Returns true when it took the clipboard's image instead of the terminal.
    var onPasteImage: (() -> Bool)?
    var onMovedToWindow: (() -> Void)?
    var onLeftWindow: (() -> Void)?
    var currentWorkingDirectory: URL?
    private let contentChangeCoalescer = TerminalContentChangeCoalescer()
    // AppKit owns local monitor tokens and requires the opaque value again for removal.
    // The view is main-actor isolated, while Swift 6 treats deinit as nonisolated.
    nonisolated(unsafe) private var keyEventMonitor: Any?
    private var shouldFocusWhenAttachedToWindow = false
    private var paneIsActive = true
    /// Colour the caret takes whenever this pane is active. Held separately because an
    /// inactive pane parks `caretColor` at `.clear`, and a theme change while parked must
    /// still be what the caret comes back as.
    private var themeCaretColor: NSColor = .textColor
    private var wordSelectionInput = TerminalWordSelectionInputState()
    private var wordSelectionResolutionGeneration = 0
    private var emacsWordSelectionEnabled = true
    /// What the user asked for. Metal can only be switched on once the view has a window, and
    /// is rebuilt on each window change, so the wish is kept and re-applied from there.
    private var wantsGPURendering = false
    private static let renderingLogger = Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-rendering")
    private var remoteControlBanner: RemoteControlBannerView?
    private var remoteControlBannerControllerName: String?
    /// Refreshes the banner when Take control automatically changes. Removed in deinit, which is nonisolated.
    nonisolated(unsafe) private var settingsObserver: NSObjectProtocol?
    private var connectionPendingLabel: NSTextField?
    private var pendingLinkClickRowText: String?
    private var isSelectingTextForCurrentGesture = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Background workspaces restore terminals that no window shows yet; they
        // must not paint until one does.
        startDisplayHidden()
        installKeyEventMonitor()
        applyDefaultCaretColors()
        installAgentActivityHandler()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installKeyEventMonitor()
        applyDefaultCaretColors()
        installAgentActivityHandler()
    }

    func setConnectionPending(_ pending: Bool, reconnecting: Bool = false) {
        connectionPendingLabel?.removeFromSuperview()
        connectionPendingLabel = nil
        guard pending else { return }
        let label = NSTextField(labelWithString: reconnecting ? "Reconnecting terminal…" : "Connecting terminal…")
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.backgroundColor = .windowBackgroundColor
        label.drawsBackground = true
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityIdentifier("terminal-connecting")
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        connectionPendingLabel = label
    }

    private func installAgentActivityHandler() {
        getTerminal().registerOscHandler(code: 7339) { [weak self] payload in
            guard let value = String(bytes: payload, encoding: .utf8),
                  let activity = ShellActivity(rawValue: value) else { return }
            self?.onShellActivity?(activity)
        }
        getTerminal().registerOscHandler(code: 7338) { [weak self] payload in
            guard let token = String(bytes: payload, encoding: .utf8) else { return }
            self?.onShellReady?(token)
        }
        getTerminal().registerOscHandler(code: AgentActivityMarker.oscCode) { [weak self] payload in
            guard let self,
                  let text = String(bytes: payload, encoding: .utf8),
                  let report = AgentActivityMarker.report(fromPayload: text) else {
                return
            }
            self.onAgentActivity?(report)
        }
        getTerminal().registerOscHandler(code: ProgramStatusReport.oscCode) { [weak self] payload in
            // With the setting off, MyTerm neither answers the probe nor reads reports. A program
            // can report without a probe, or keep reporting after the setting changes.
            guard let self, UserDefaults.standard.bool(forKey: ProgramStatusReport.settingKey),
                  let text = String(bytes: payload, encoding: .utf8) else { return }
            if ProgramStatusReport.isProbe(text) {
                if self.sendsTerminalResponses {
                    self.getTerminal().sendResponse(text: ProgramStatusReport.probeReply)
                } else {
                    self.onProgramStatusProbe?()
                }
            } else if let report = ProgramStatusReport(payload: text) {
                self.onProgramStatus?(report)
            }
        }
    }

    deinit {
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
        }
        if let keyEventMonitor {
            NSEvent.removeMonitor(keyEventMonitor)
        }
    }

    func setRemoteControlBanner(active: Bool, controllerName: String? = nil,
                                takeControl: @escaping @MainActor () -> Void) {
        if active {
            let banner = remoteControlBanner ?? RemoteControlBannerView()
            banner.takeControl = takeControl
            remoteControlBannerControllerName = controllerName
            remoteControlBanner = banner
            refreshRemoteControlBanner()
            if banner.superview == nil { addSubview(banner) }
            if settingsObserver == nil {
                // The setting changes the banner at once, without a change of control.
                let refresh: @MainActor () -> Void = { [weak self] in self?.refreshRemoteControlBanner() }
                settingsObserver = NotificationCenter.default.addObserver(
                    forName: UserDefaults.didChangeNotification, object: nil, queue: .main
                ) { _ in
                    MainActor.assumeIsolated { refresh() }
                }
            }
            needsLayout = true
        } else {
            remoteControlBanner?.removeFromSuperview()
            remoteControlBanner = nil
            remoteControlBannerControllerName = nil
            if let settingsObserver { NotificationCenter.default.removeObserver(settingsObserver) }
            settingsObserver = nil
        }
    }

    /// "Sized by" only while a named device holds control. A pause kept on this Mac after that
    /// device let go shows the input-paused banner.
    private func refreshRemoteControlBanner() {
        guard let banner = remoteControlBanner else { return }
        let showsStatus = UserDefaults.standard.bool(forKey: AutomaticRemoteControl.settingKey)
            && remoteControlBannerControllerName != nil
        let name = showsStatus ? remoteControlBannerControllerName : nil
        guard name != banner.sizedByName || !banner.hasPresentation else { return }
        banner.showsSizedBy(name)
    }

    override func layout() {
        super.layout()
        guard let banner = remoteControlBanner else { return }
        if banner.isSizedByStatus {
            // Quiet and in the corner, so the smaller grid it describes stays in view.
            let size = banner.fittingSize
            let width = min(size.width, bounds.width)
            banner.frame = NSRect(x: max(0, bounds.width - width - 8), y: max(0, bounds.height - 34),
                                  width: width, height: 26)
            return
        }
        let width = min(max(280, bounds.width * 0.55), bounds.width)
        banner.frame = NSRect(
            x: max(0, (bounds.width - width) / 2),
            y: max(0, bounds.height - 44),
            width: width,
            height: 36
        )
    }

    override func dataReceived(slice: ArraySlice<UInt8>) {
        onRawOutput?(Data(slice))
        let originalMouseReporting = allowMouseReporting
        if selectionActive {
            allowMouseReporting = false
        }
        defer { allowMouseReporting = originalMouseReporting }

        super.dataReceived(slice: slice)
        let hadPendingMovement = wordSelectionInput.hasPendingMovement
        let pendingInput = wordSelectionInput.observeCursorPosition(
            terminalInputCursorPosition(),
            characterDistance: terminalInputCharacterDistance
        )
        if let pendingInput {
            send(pendingInput)
        }
        if hadPendingMovement,
           (pendingInput != nil || !wordSelectionInput.hasPendingMovement) {
            scheduleWordSelectionResolutionIfNeeded()
        }
        contentChangeCoalescer.notify { [weak self] in
            self?.onContentChanged?()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previous = frame.size
        super.setFrameSize(newSize)
        if previous != newSize { onPersistentImageGeometryChanged?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if window != nil { onPersistentImageGeometryChanged?() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            onPersistentImageGeometryChanged?()
            onMovedToWindow?()
        } else {
            onLeftWindow?()
        }
        applyGPURendering()
        guard window != nil, shouldFocusWhenAttachedToWindow else { return }
        focusWhenPossible()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        isSelectingTextForCurrentGesture = false
        super.mouseDown(with: event)
        isSelectingTextForCurrentGesture = selectionActive
    }

    override func mouseDragged(with event: NSEvent) {
        isSelectingTextForCurrentGesture = true
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        if event.modifierFlags.contains(.command), !isSelectingTextForCurrentGesture {
            pendingLinkClickRowText = terminalRowText(at: event)
        }
        defer {
            pendingLinkClickRowText = nil
            isSelectingTextForCurrentGesture = false
        }
        super.mouseUp(with: event)
    }

    func focusWhenPossible() {
        guard let window else {
            shouldFocusWhenAttachedToWindow = true
            return
        }
        shouldFocusWhenAttachedToWindow = false
        window.makeFirstResponder(self)
    }

    func setPaneActive(_ isActive: Bool) {
        guard paneIsActive != isActive else { return }
        paneIsActive = isActive
        updateCaretColor()
        needsDisplay = true
    }

    /// Seeds the caret from the system text colours so a view built before its first
    /// `apply(runtimeConfiguration:)` never shows SwiftTerm's accent-coloured default.
    private func applyDefaultCaretColors() {
        caretTextColor = .textBackgroundColor
        updateCaretColor()
    }

    private func updateCaretColor() {
        caretColor = paneIsActive ? themeCaretColor : .clear
    }

    func apply(runtimeConfiguration: TerminalRuntimeConfiguration) {
        font = MyTermTerminalFontResolver.resolve(
            named: runtimeConfiguration.fontName,
            size: runtimeConfiguration.fontSize
        )
        optionAsMetaKey = runtimeConfiguration.optionAsMeta
        emacsWordSelectionEnabled = runtimeConfiguration.emacsWordSelectionEnabled
        wantsGPURendering = runtimeConfiguration.gpuRendering
        applyGPURendering()
        changeScrollback(runtimeConfiguration.scrollbackLines)
        getTerminal().setCursorStyle(runtimeConfiguration.appearance.cursor.swiftTermStyle)
        let foreground = runtimeConfiguration.appearance.foreground?.nsColor ?? .textColor
        let background = runtimeConfiguration.appearance.background?.nsColor ?? .textBackgroundColor
        nativeForegroundColor = foreground
        nativeBackgroundColor = background
        // SwiftTerm fills the block caret with `caretColor` and redraws the covered glyph in
        // `caretTextColor`, so tying those to the theme's text and background colours makes the
        // caret an inverse block at full text contrast. Left unset, SwiftTerm defaults the caret
        // to the macOS accent colour, which barely registers against a dark terminal background.
        themeCaretColor = foreground
        caretTextColor = background
        updateCaretColor()
        needsDisplay = true
    }

    /// Switches the renderer to match the preference. Metal needs a window to bind to, so a
    /// view that is not in one yet waits for `viewDidMoveToWindow`. A pane that cannot get
    /// Metal stays on CoreGraphics: the preference is global, but the hardware is per pane.
    private func applyGPURendering() {
        guard window != nil else { return }
        guard isUsingMetalRenderer != wantsGPURendering else { return }
        do {
            try setUseMetal(wantsGPURendering)
        } catch {
            Self.renderingLogger.trace(
                "Staying on CoreGraphics: Metal could not start: \(String(describing: error), privacy: .public)"
            )
        }
    }

    func renderedText(maximumCharacters: Int) -> String {
        let terminal = getTerminal()

        // SwiftTerm does not expose the inactive normal buffer line-by-line. Keep
        // the existing behavior while an alternate-screen app is active, but use
        // a bounded tail walk for the normal buffer so snapshotting does not copy
        // and decode the full scrollback on every content change.
        guard !terminal.isCurrentBufferAlternate else {
            let data = terminal.getBufferAsData(kind: .normal)
            let text = String(data: data, encoding: .utf8) ?? ""
            return TerminalOutputSnapshot.plainText(from: text, maximumCharacters: maximumCharacters)
        }

        let buffer = terminal.buffer
        let firstRow = buffer.totalLinesTrimmed
        var rowAfterLast = firstRow + buffer.yDisp + terminal.rows
        while terminal.getScrollInvariantLine(row: rowAfterLast) != nil {
            rowAfterLast += 1
        }

        var lines: [String] = []
        var collectedCharacters = 0
        var row = rowAfterLast - 1
        while row >= firstRow, collectedCharacters < maximumCharacters,
              let line = terminal.getScrollInvariantLine(row: row) {
            let text = line.translateToString(trimRight: true)
            lines.append(text)
            collectedCharacters += text.count + 1
            row -= 1
        }

        let text = lines.reversed().joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        return TerminalOutputSnapshot.plainText(from: text, maximumCharacters: maximumCharacters)
    }

    /// The normal buffer with soft-wrapped rows joined into logical lines, the way SwiftTerm's search
    /// reads them (`SearchLineCache.translateBufferLineToStringWithWrap`): a row that wraps keeps its
    /// trailing blanks, a wide character that did not fit at the end of a row drops that row's
    /// filler cell, and a wrapped row is not a new line. Like `renderedText` it is a bounded walk
    /// from the end, and while an alternate screen is up it falls back to that method's answer.
    func searchableText(maximumCharacters: Int) -> String {
        let terminal = getTerminal()
        guard !terminal.isCurrentBufferAlternate else { return renderedText(maximumCharacters: maximumCharacters) }

        let firstRow = terminal.buffer.totalLinesTrimmed
        var rowAfterLast = firstRow + terminal.buffer.yDisp + terminal.rows
        while terminal.getScrollInvariantLine(row: rowAfterLast) != nil { rowAfterLast += 1 }

        var logicalLines: [String] = []
        var pending = ""
        var collectedCharacters = 0
        var row = rowAfterLast - 1
        while row >= firstRow, collectedCharacters < maximumCharacters,
              let line = terminal.getScrollInvariantLine(row: row) {
            let next = terminal.getScrollInvariantLine(row: row + 1)
            let wrapsToNext = next?.isWrapped ?? false
            var text = line.translateToString(
                trimRight: !wrapsToNext, startCol: 0, endCol: -1, skipNullCellsFollowingWide: true,
                characterProvider: { terminal.getCharacter(for: $0) }
            ).replacingOccurrences(of: "\u{0}", with: " ")
            if wrapsToNext, let next, line.count > 0 {
                let lastCell = line[line.count - 1]
                if lastCell.getCharacter() == "\u{0}", lastCell.width <= 1, next.getWidth(index: 0) == 2,
                   !text.isEmpty {
                    text.removeLast()
                }
            }
            pending = text + pending
            if !line.isWrapped {
                logicalLines.append(pending)
                collectedCharacters += pending.count + 1
                pending = ""
            }
            row -= 1
        }
        if !pending.isEmpty { logicalLines.append(pending) }

        let text = logicalLines.reversed().joined(separator: "\n") + (logicalLines.isEmpty ? "" : "\n")
        return TerminalOutputSnapshot.plainText(from: text, maximumCharacters: maximumCharacters)
    }

    /// Selects the match of `text` with `occurrenceFromEnd` later matches after it. After
    /// `clearSearch()` the first backwards search starts from the end of the buffer, and each
    /// further one starts before the previous match, so stepping back N+1 times lands on it.
    /// A backwards search wraps to the last match once it runs out, so the match count is checked
    /// first: asking for an occurrence that does not exist must not land on a different one.
    func revealMatch(_ text: String, occurrenceFromEnd: Int) {
        // The find searches the active buffer, and `renderedText` reads the normal one while an
        // alternate screen is up, so a count made from that text means nothing to the find.
        guard !text.isEmpty, occurrenceFromEnd >= 0, !getTerminal().isCurrentBufferAlternate else { return }
        let options = SearchOptions(caseSensitive: false, regex: false, wholeWord: false)
        // The count searches the whole buffer from the top, whatever the current search state, so it
        // can run first: a reveal that cannot happen must leave the person's selection alone.
        guard searchMatchSummary(text, options: options, limit: occurrenceFromEnd + 1).total > occurrenceFromEnd else {
            return
        }
        clearSearch()
        // Only the last step scrolls; the ones before it just move the search position.
        for step in 0...occurrenceFromEnd {
            guard findPrevious(text, options: options, scrollToResult: step == occurrenceFromEnd) else { return }
        }
    }

    func presentPersistedOutput(_ output: String, maximumCharacters: Int = 8_192) {
        let prelude = TerminalOutputSnapshot.plainText(from: output, maximumCharacters: maximumCharacters)
        guard !prelude.isEmpty else { return }
        feed(text: prelude)
    }

    nonisolated static func isShellWordSelectionEditing(
        isAlternateScreen: Bool,
        childFileDescriptor: Int32,
        shellProcessID: pid_t,
        foregroundProcessGroup: pid_t,
        shellProcessGroup: pid_t
    ) -> Bool {
        !isAlternateScreen
            && childFileDescriptor >= 0
            && shellProcessID > 0
            && foregroundProcessGroup > 0
            && shellProcessGroup > 0
            && foregroundProcessGroup == shellProcessGroup
    }

    private func isShellWordSelectionEditing() -> Bool {
        if onPersistentInput != nil {
            return !getTerminal().isCurrentBufferAlternate && persistentShellIsForeground
        }
        let childFileDescriptor = process.childfd
        let shellProcessID = process.shellPid
        guard !getTerminal().isCurrentBufferAlternate,
              childFileDescriptor >= 0,
              shellProcessID > 0 else {
            return false
        }
        return Self.isShellWordSelectionEditing(
            isAlternateScreen: false,
            childFileDescriptor: childFileDescriptor,
            shellProcessID: shellProcessID,
            foregroundProcessGroup: tcgetpgrp(childFileDescriptor),
            shellProcessGroup: getpgid(shellProcessID)
        )
    }

    private func installKeyEventMonitor() {
        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            // A release goes to the pane that holds its press, even after focus has moved.
            if event.type == .keyUp, self.onKeyUpWithoutControl?(event) == true { return nil }
            guard self.window?.firstResponder === self, event.type == .keyDown else { return event }
            if self.onKeyWithoutControl?(event) == true { return nil }
            return self.translateKeyEvent(event)
        }
    }

    /// Sends a key that waited for control, through the same path a live key takes.
    func replayKeyEvent(_ event: NSEvent) {
        if event.type == .keyUp {
            keyUp(with: event)
        } else if let unhandled = translateKeyEvent(event) {
            keyDown(with: unhandled)
        }
    }

    /// Page Up and Page Down scroll this view's history in the normal screen, unless a program asked for every key.
    func keyScrollsLocally(_ event: NSEvent) -> Bool {
        // In the alternate screen, SwiftTerm sends paging keys to the program.
        guard getTerminal().keyboardEnhancementFlags.isEmpty, !getTerminal().isCurrentBufferAlternate,
              let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
        // SwiftTerm handles Option as Meta and Control before paging, and both send input.
        let flags = event.modifierFlags
        if flags.contains(.control) || (optionAsMetaKey && flags.contains(.option) && !flags.contains(.command)) {
            return false
        }
        return Int(scalar.value) == NSPageUpFunctionKey || Int(scalar.value) == NSPageDownFunctionKey
    }

    /// Sends the keys MyTerm encodes itself and returns any other key for SwiftTerm.
    private func translateKeyEvent(_ event: NSEvent) -> NSEvent? {
        let input = TerminalInputEvent(
            keyCode: event.keyCode,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
            modifiers: TerminalInputModifiers(event.modifierFlags)
        )
        let kittyKeyboardEnabled = !getTerminal().keyboardEnhancementFlags.isEmpty
        if let sequence = wordSelectionInput.sequence(
            for: input,
            kittyKeyboardEnabled: kittyKeyboardEnabled,
            normalShellEditing: isShellWordSelectionEditing(),
            emacsLineEditing: emacsWordSelectionEnabled,
            cursorPosition: terminalInputCursorPosition(),
            characterDistance: terminalInputCharacterDistance
        ) {
            send(sequence)
            scheduleWordSelectionResolutionIfNeeded()
            return nil
        }
        let shouldInspectPasteboard = input.keyCode == 9 && input.modifiers.meaningful == [.command]
        if shouldInspectPasteboard, acceptsUserInput, onPasteImage?() == true { return nil }
        guard let sequence = TerminalInputTranslator.sequence(
            for: input,
            kittyKeyboardEnabled: kittyKeyboardEnabled,
            clipboardContainsImage: shouldInspectPasteboard && TerminalPasteboard.containsImage(in: .general)
        ) else {
            return event
        }
        send(sequence)
        return nil
    }

    private func scheduleWordSelectionResolutionIfNeeded() {
        wordSelectionResolutionGeneration &+= 1
        guard wordSelectionInput.hasPendingMovement else { return }
        let generation = wordSelectionResolutionGeneration

        Task { @MainActor [weak self] in
            // A shell emits no cursor response when a word motion hits the
            // input boundary. Wait briefly for a real response, then resolve
            // that silent boundary motion so later selection keys can proceed.
            try? await Task.sleep(for: .milliseconds(200))
            guard let self,
                  self.wordSelectionResolutionGeneration == generation,
                  self.wordSelectionInput.hasPendingMovement else {
                return
            }
            self.resolveTimedOutWordSelectionMovement()
        }
    }

    private func resolveTimedOutWordSelectionMovement() {
        let position = terminalInputCursorPosition()
        if let pendingInput = wordSelectionInput.observeCursorPosition(
            position,
            characterDistance: terminalInputCharacterDistance
        ) {
            send(pendingInput)
            scheduleWordSelectionResolutionIfNeeded()
            return
        }
        guard wordSelectionInput.hasPendingMovement else {
            scheduleWordSelectionResolutionIfNeeded()
            return
        }
        if let pendingInput = wordSelectionInput.resolvePendingMovementAsNoOp(at: position) {
            send(pendingInput)
        }
        scheduleWordSelectionResolutionIfNeeded()
    }

    private func terminalInputCursorPosition() -> TerminalInputCursorPosition {
        let terminal = getTerminal()
        let buffer = terminal.buffer
        return .live(
            column: buffer.x,
            row: buffer.y,
            lineCount: terminalBufferLineCount(terminal),
            viewportRows: terminal.rows
        )
    }

    /// SwiftTerm exposes the live cursor relative to `yBase`, but keeps `yBase`
    /// internal. Derive it from the active buffer's current line count instead
    /// of using `yDisp`, which points at scrollback while the user is scrolled up.
    private func terminalBufferLineCount(_ terminal: Terminal) -> Int {
        let buffer = terminal.buffer
        let firstRow = buffer.totalLinesTrimmed
        var lowerBound = firstRow
        var upperBound = firstRow + buffer.getCorrectBufferLength(terminal.rows)

        while lowerBound < upperBound {
            let row = lowerBound + (upperBound - lowerBound) / 2
            if terminal.getScrollInvariantLine(row: row) == nil {
                upperBound = row
            } else {
                lowerBound = row + 1
            }
        }

        return lowerBound - firstRow
    }

    private func terminalInputCharacterDistance(
        from first: TerminalInputCursorPosition,
        to second: TerminalInputCursorPosition
    ) -> Int {
        getTerminal().getText(
            start: Position(col: first.column, row: first.row),
            end: Position(col: second.column, row: second.row)
        ).count
    }

    override func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard !isSelectingTextForCurrentGesture else { return }
        if let onRemoteLink {
            if !onRemoteLink(link), let url = TerminalLinkRouter.externalURL(from: link) {
                super.requestOpenLink(source: source, link: url.absoluteString, params: params)
            }
            return
        }
        guard let url = TerminalLinkRouter.url(
            from: link,
            clickedRowText: pendingLinkClickRowText,
            workingDirectory: currentWorkingDirectory
        ) else {
            if let url = TerminalLinkRouter.externalURL(from: link) {
                super.requestOpenLink(source: source, link: url.absoluteString, params: params)
            }
            return
        }
        onOpenWebURL?(url)
    }

    override func paste(_ sender: Any) {
        if acceptsUserInput, onPasteImage?() == true { return }
        super.paste(sender)
    }

    func showFindBar() {
        // SwiftTerm only exposes its find bar through the AppKit text-finder action, which reads
        // the action out of the sender's tag, so a detached menu item is the way to drive it.
        let action = NSMenuItem()
        action.tag = NSTextFinder.Action.showFindInterface.rawValue
        performTextFinderAction(action)
    }

    /// The bytes that put text at the prompt without running it.
    func pasteBytes(for text: String) throws -> Data {
        guard !text.isEmpty, text.utf8.count <= 64 * 1_024,
              !text.unicodeScalars.contains(where: { ($0.value < 32 && $0 != "\n" && $0 != "\t") || $0.value == 127 }) else {
            throw TerminalRemoteSessionError.invalidInput
        }
        let bracketed = getTerminal().bracketedPasteMode
        guard bracketed || !text.contains("\n") else {
            throw TerminalSessionFailure(message: "This terminal has not enabled bracketed paste. Multiline text cannot be inserted safely. Wait for a compatible prompt or insert one line at a time.")
        }
        return Data((bracketed ? "\u{1b}[200~" + text + "\u{1b}[201~" : text).utf8)
    }

    private func terminalRowText(at event: NSEvent) -> String? {
        let terminal = getTerminal()
        guard terminal.rows > 0,
              let cellSize = cellSizeInPixels(source: terminal),
              cellSize.height > 0 else {
            return nil
        }

        let backingScale = max(window?.backingScaleFactor ?? 1, 1)
        let cellHeight = CGFloat(cellSize.height) / backingScale
        let localPoint = convert(event.locationInWindow, from: nil)
        let screenRow = min(
            max(Int((bounds.height - localPoint.y) / cellHeight), 0),
            terminal.rows - 1
        )
        let bufferRow = screenRow + terminal.buffer.yDisp
        return terminal.getText(
            start: Position(col: 0, row: bufferRow),
            end: Position(col: terminal.cols, row: bufferRow)
        )
    }
}

@MainActor
private final class RemoteControlBannerView: NSVisualEffectView {
    var takeControl: (@MainActor () -> Void)?
    private let label = NSTextField(labelWithString: "Input is paused on this Mac")
    private let button = NSButton(title: "Request control", target: nil, action: nil)
    /// Take control automatically shows a small "Sized by" status instead of the banner.
    private(set) var isSizedByStatus = false
    private(set) var sizedByName: String?
    private(set) var hasPresentation = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 8

        label.translatesAutoresizingMaskIntoConstraints = false
        label.textColor = .labelColor
        button.target = self
        button.action = #selector(takeControlPressed)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .rounded
        let controlHelp = "Switches input and resizing to this Mac immediately."
        button.toolTip = controlHelp
        button.setAccessibilityHelp(controlHelp)
        addSubview(label)
        addSubview(button)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    /// `nil` shows the banner. A device name shows "Sized by <device>" with Take over.
    func showsSizedBy(_ deviceName: String?) {
        isSizedByStatus = deviceName != nil
        sizedByName = deviceName
        hasPresentation = true
        if let deviceName {
            label.stringValue = "Sized by \(deviceName)"
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            button.title = "Take over"
            button.controlSize = .small
            button.bezelStyle = .inline
            layer?.cornerRadius = 13
        } else {
            label.stringValue = "Input is paused on this Mac"
            label.textColor = .labelColor
            label.font = .systemFont(ofSize: NSFont.systemFontSize)
            button.title = "Request control"
            button.controlSize = .regular
            button.bezelStyle = .rounded
            layer?.cornerRadius = 8
        }
        superview?.needsLayout = true
    }

    @objc private func takeControlPressed() {
        takeControl?()
    }
}

enum TerminalPasteboard {
    /// The image on the clipboard in a form a server accepts.
    static func imageData(in pasteboard: NSPasteboard) throws -> Data {
        if let png = pasteboard.data(forType: .png) { return png }
        if let tiff = pasteboard.data(forType: .tiff) {
            guard let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
                throw TerminalRemoteSessionError.invalidInput
            }
            return png
        }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        guard let url = urls.first(where: { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }) else {
            throw TerminalRemoteSessionError.invalidInput
        }
        return try Data(contentsOf: url)
    }

    static func containsImage(in pasteboard: NSPasteboard) -> Bool {
        if pasteboard.availableType(from: [.png, .tiff]) != nil {
            return true
        }

        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        guard let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] else {
            return false
        }
        return fileURLs.contains { url in
            guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
            return type.conforms(to: .image)
        }
    }
}

private extension TerminalInputModifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        var modifiers: TerminalInputModifiers = []
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.capsLock) { modifiers.insert(.capsLock) }
        if flags.contains(.numericPad) { modifiers.insert(.numericPad) }
        self = modifiers
    }
}

private enum MyTermTerminalFontResolver {
    static func resolve(named name: String?, size: Double) -> NSFont {
        let resolvedSize = max(CGFloat(size), 1)
        if let name, let font = NSFont(name: name, size: resolvedSize) {
            return font
        }
        return NSFont.monospacedSystemFont(ofSize: resolvedSize, weight: .regular)
    }
}

private extension TerminalColor {
    var nsColor: NSColor {
        NSColor(
            red: CGFloat(red) / CGFloat(UInt16.max),
            green: CGFloat(green) / CGFloat(UInt16.max),
            blue: CGFloat(blue) / CGFloat(UInt16.max),
            alpha: 1
        )
    }
}

private extension TerminalCursorConfiguration {
    var swiftTermStyle: CursorStyle {
        switch (shape, blinks) {
        case (.block, true): .blinkBlock
        case (.block, false): .steadyBlock
        case (.underline, true): .blinkUnderline
        case (.underline, false): .steadyUnderline
        case (.bar, true): .blinkBar
        case (.bar, false): .steadyBar
        }
    }
}

extension SwiftTermTerminalSession: @preconcurrency LocalProcessTerminalViewDelegate {
    public func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {
        recordRemoteGeometry(columns: newCols, rows: newRows)
    }

    public func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        onEvent?(.titleChanged(title))
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let workingDirectory = TerminalWorkingDirectoryNormalizer.normalize(directory) else { return }
        emitWorkingDirectoryChanged(workingDirectory)
    }

    public func processTerminated(source: TerminalView, exitCode: Int32?) {
        emitTermination(exitCode: exitCode)
    }
}

/// A resume the app types itself, for a server that cannot run it. Both things must be true before
/// it goes out: the server has said it will not, and the shell has announced its prompt. If the
/// shell's integration failed, it never goes out.
struct DeferredResume: Equatable {
    private(set) var command: String?
    private var serverDeclined = false
    private var shellIsReady = false
    private var blockingFailure: TerminalSessionFailure?
    private var preempted = false

    init(command: String? = nil) { self.command = command }

    /// The saved command changed while the fallback was waiting. Nothing is typed for the old one.
    mutating func replace(command: String?) { self.command = command }

    mutating func cancel(currentCommand: String?, previousRearm: String?, currentRearm: String?) -> String? {
        defer { self.command = nil }
        guard let pending = command, let currentCommand, previousRearm == currentRearm else { return nil }
        let notice = "The restore settings changed while the saved agent command was pending. Check whether the agent is already open before retrying."
        guard pending == currentCommand || currentRearm != nil else { return notice }
        return notice + " The current command to run from the original directory is shown below.\n" + currentCommand
    }

    static func uncertainNotice(command: String) -> String {
        "MyTerm could not confirm whether the saved agent command started. Check whether the agent is already open before running this command from its original directory.\n" + command
    }

    /// A person typed in the pane. The shell is theirs now, so the command never goes in with it.
    mutating func userTyped() { if command != nil { preempted = true } }

    mutating func serverCannotRun() { serverDeclined = true }
    mutating func shellReady() { shellIsReady = true }
    mutating func block(_ failure: TerminalSessionFailure) { blockingFailure = failure }

    mutating func takeBlocked() -> (command: String, failure: TerminalSessionFailure)? {
        guard serverDeclined, let blockingFailure, let command else { return nil }
        self.command = nil
        return (command, blockingFailure)
    }

    /// The command that was held back because a person got to the pane first, so it can be shown
    /// to them instead of typed.
    mutating func takePreempted() -> String? {
        guard serverDeclined, preempted, blockingFailure == nil, let command else { return nil }
        self.command = nil
        return command
    }

    mutating func take() -> String? {
        guard serverDeclined, shellIsReady, blockingFailure == nil, !preempted, let command else { return nil }
        self.command = nil
        return command
    }
}


/// Input sent just before a connection dropped may never have reached the shell. It is never sent
/// again by itself: the person is told, and decides.
enum UncertainInput {
    static let message = "Some input may not have reached this terminal before it disconnected. Check the shell before sending it again."

    /// A different shell means the input is certainly not in it, however quickly the pane came back.
    static func isWorthSaying(shellChanged: Bool, gapWasNoticeable: Bool) -> Bool {
        shellChanged || gapWasNoticeable
    }
}

/// When an attachment dropped, so a reattach can tell a blip from an outage.
struct RustReconnectGap {
    static let defaultGrace: Duration = .seconds(5)
    private var droppedAt: ContinuousClock.Instant?
    private let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    /// Only the first drop counts: a retry that fails again is still the same outage.
    /// - Returns: Whether this is the first drop of the outage.
    @discardableResult
    mutating func dropped() -> Bool {
        guard droppedAt == nil else { return false }
        droppedAt = now()
        return true
    }

    /// How long the outage has lasted, or nil when no drop has been recorded.
    func elapsed() -> Duration? { droppedAt.map { $0.duration(to: now()) } }

    /// How much longer the pane's own label should wait before appearing, or nil to show it at once.
    /// It waits whenever an outage has been recorded and is still inside the grace.
    func labelDelay(grace: Duration) -> Duration? {
        guard let elapsed = elapsed(), elapsed < grace else { return nil }
        return grace - elapsed
    }

    /// Whether the outage so far is long enough to be worth telling the person about.
    /// - Parameter whenNeverDropped: The answer when no drop was recorded, as for a pane that was
    ///   never connected.
    func isNoticeable(grace: Duration, whenNeverDropped: Bool) -> Bool {
        elapsed().map { $0 >= grace } ?? whenNeverDropped
    }

    /// Returns whether the pane was away long enough to be worth telling the person about.
    mutating func reattached(grace: Duration) -> Bool {
        defer { droppedAt = nil }
        guard let droppedAt else { return false }
        return droppedAt.duration(to: now()) >= grace
    }
}
