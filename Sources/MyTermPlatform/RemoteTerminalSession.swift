import AppKit
import Foundation
import MyTermContinuity
import MyTermCore
import MyTermRemote
import Observation
import SwiftTerm

/// One terminal session of another server, as a pane drives it. `AccountTerminal` is the real one.
public protocol RemoteTerminalChannel: Sendable {
    var events: AsyncStream<AccountTerminal.Event> { get }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws
    func setControl(_ take: Bool) async throws
    func sendInput(_ input: Data) async throws
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws
    func close() async
}

extension AccountTerminal: RemoteTerminalChannel {}

/// What connects a pane to its server.
public struct RemoteTerminalLink {
    public var channel: any RemoteTerminalChannel
    public var clientID: UUID
    public var uploadImage: @Sendable (Data) async throws -> String

    public init(channel: any RemoteTerminalChannel, clientID: UUID,
                uploadImage: @escaping @Sendable (Data) async throws -> String) {
        self.channel = channel
        self.clientID = clientID
        self.uploadImage = uploadImage
    }
}

/// What a remote pane says about itself, and whether this Mac may type into it.
public struct RemotePaneState: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case connecting
        case live
        /// The server cannot be reached. The pane keeps its last screen and reconnects by itself.
        case paused(String)
        case ended(String)
    }

    public var phase = Phase.connecting
    public private(set) var hasControl = false
    public private(set) var heldElsewhere = false

    public init() {}

    public mutating func control(_ controller: NativeTerminalWire.Controller, clientID: UUID) {
        hasControl = controller.owner == clientID && controller.ownerConnected
        heldElsewhere = controller.owner != clientID && controller.owner != nil && controller.ownerConnected
    }

    public mutating func disconnected(_ phase: Phase) {
        self.phase = phase
        hasControl = false
        heldElsewhere = false
    }

    /// Control is taken when nobody is using it, never from a device that is.
    public static func takesControl(from controller: NativeTerminalWire.Controller, clientID: UUID) -> Bool {
        !controller.ownerConnected || controller.owner == nil || controller.owner == clientID
    }
}

/// A terminal whose shell is on another of the account's servers, shown in the same view as a
/// local one so find, links, theme and keys behave alike. Releasing it detaches and leaves the
/// shell running; only the server can stop it.
@MainActor
@Observable
public final class RemoteTerminalSession: TerminalProcessSession {
    private enum Outbound: Sendable {
        case input(Data)
        case resize
        case takeControl
    }

    /// Keys typed while another device holds control wait this long for the server to hand it over.
    private static let takeoverWait = Duration.seconds(5)
    private static let maximumHeldKeys = 64
    /// A screen that cannot be shown is asked for again this many times before the pane says so.
    private static let screenAttempts = 3

    public let serverName: String
    public private(set) var state = RemotePaneState()
    @ObservationIgnored public var onEvent: (@MainActor (TerminalSessionEvent) -> Void)?
    /// Asked for when the pane is on screen, or due another try, without a connection.
    @ObservationIgnored public var onNeedsLink: (@MainActor () -> Void)?
    /// Typed once this Mac first controls the shell, such as the command that rejoins an agent.
    @ObservationIgnored public var firstCommand: String?
    /// The pane came on screen or left it.
    @ObservationIgnored public var onVisibilityChanged: (@MainActor () -> Void)?
    @ObservationIgnored var screenRetryDelay: (Int) -> Duration = { .seconds(1 << min($0, 4)) }
    @ObservationIgnored private var screenFailures = 0
    @ObservationIgnored private var screenRetry: Task<Void, Never>?
    /// Set while the connection was given to another pane, so that taking it up again does not
    /// announce what an agent had already been seen to do.
    @ObservationIgnored private var resumesQuietly = false

    @ObservationIgnored let terminal = MyTermLocalProcessTerminalView(frame: .zero)
    @ObservationIgnored private var link: RemoteTerminalLink?
    /// The server acknowledges no input, so, as for this Mac's terminals, output that arrives once
    /// everything typed has been sent is what shows it arrived.
    @ObservationIgnored private var doubtfulInputShell: UInt32?
    @ObservationIgnored private var inputInFlight = 0
    @ObservationIgnored private var attachedShell: UInt32?
    @ObservationIgnored private var reconnectGap = RustReconnectGap()
    @ObservationIgnored var reconnectNoticeGrace: Duration = RustReconnectGap.defaultGrace
    @ObservationIgnored private var outbound: AsyncStream<Outbound>.Continuation?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var heldKeys: [NSEvent] = []
    @ObservationIgnored private var takeoverExpiry: Task<Void, Never>?
    @ObservationIgnored private var contentChangeHandler: (@MainActor () -> Void)?
    @ObservationIgnored private var pasteboard = NSPasteboard.general
    /// What the server's list last said, so that only changes are reported.
    @ObservationIgnored private var listedAgent: (agent: String, state: AccountSession.AgentState)?
    @ObservationIgnored private var listedTitle: String?
    @ObservationIgnored private var listedProcess: String?
    /// The next listing restores what an agent was doing before this attachment.
    @ObservationIgnored private var awaitsAgentRestore = true

    public var isLinked: Bool { link != nil }
    public var isOnScreen: Bool { terminal.window != nil }
    /// Without a connection, and free to be given one.
    public var wantsLink: Bool {
        link == nil && !isEnded && screenRetry == nil && screenFailures < Self.screenAttempts
    }

    public init(serverName: String, runtimeConfiguration: TerminalRuntimeConfiguration,
                pasteboard: NSPasteboard = .general) {
        self.serverName = serverName
        self.pasteboard = pasteboard
        terminal.autoresizingMask = [.width, .height]
        terminal.processDelegate = self
        // The server answers the program's questions; a second answer from here would be typed input.
        terminal.sendsTerminalResponses = false
        terminal.acceptsUserInput = false
        terminal.automaticallyResizesTerminal = false
        terminal.apply(runtimeConfiguration: runtimeConfiguration)
        installViewHandlers()
        showConnecting(reconnecting: false)
    }

    // MARK: Connection

    public func connect(_ link: RemoteTerminalLink) {
        guard self.link == nil, !isEnded else { return }
        self.link = link
        screenRetry?.cancel()
        screenRetry = nil
        state.disconnected(.connecting)
        showConnecting(reconnecting: false)
        let channel = link.channel
        let (stream, continuation) = AsyncStream<Outbound>.makeStream()
        outbound = continuation
        reading = Task { [weak self] in
            for await event in channel.events {
                await self?.handle(event)
            }
        }
        // One writer, so keys arrive in the order they were typed.
        writing = Task { [weak self] in
            for await message in stream {
                await self?.send(message, over: channel)
            }
        }
    }

    /// Drops the connection, keeping the screen, so that another one can be made.
    public func disconnect() {
        guard let link else { return }
        self.link = nil
        outbound?.finish()
        outbound = nil
        // Whatever had not been sent never will be, and stays in doubt.
        inputInFlight = 0
        reading?.cancel()
        writing?.cancel()
        dropHeldKeys()
        if !isEnded {
            state.disconnected(.connecting)
            updateAvailability()
        }
        Task { [channel = link.channel] in await channel.close() }
    }

    /// Gives the connection up for a pane that is being looked at. The shell runs on, and the
    /// screen comes back with everything it wrote when this one is shown again.
    public func yieldConnection() {
        guard link != nil else { return }
        resumesQuietly = true
        // The server's list now speaks for this pane, including its title.
        listedTitle = nil
        disconnect()
    }

    /// The server answers again. A pane that is not connected stops saying it is unreachable.
    public func serverReachable() {
        guard link == nil, wantsLink, case .paused = state.phase else { return }
        state.disconnected(.connecting)
        updateAvailability()
        onEvent?(.transportAttached)
    }

    /// The server cannot be connected to at all, for instance because it is not yet listed.
    public func connectionFailed(_ reason: String) {
        guard wantsLink else { return }
        paused(reason)
    }

    private var isEnded: Bool {
        if case .ended = state.phase { return true }
        return false
    }

    public func takeControl() { outbound?.yield(.takeControl) }

    func handle(_ event: AccountTerminal.Event) async {
        guard let link else { return }
        switch event {
        case .attached(let attachment):
            await attached(attachment, over: link)
        case .output(let bytes):
            if inputInFlight == 0 { doubtfulInputShell = nil }
            terminal.dataReceived(slice: [UInt8](bytes)[...])
        case .geometry(let columns, let rows):
            terminal.applyTerminalGeometry(columns: Int(columns), rows: Int(rows))
        case .control(let controller, let rejected):
            if rejected {
                dropHeldKeys()
                onEvent?(.runtimeNotice("Terminal control changed before the request was accepted."))
            }
            applyControl(controller, clientID: link.clientID)
        case .reconnecting(let reason):
            paused(reason)
        case .ended(let reason):
            state.disconnected(.ended(reason))
            updateAvailability()
            terminal.setConnectionPending(false)
            onEvent?(.runtimeNotice(reason))
            onEvent?(.processTerminated(exitCode: nil))
        }
    }

    private func attached(_ attachment: NativeRelayTerminalOwner.Attachment, over link: RemoteTerminalLink) async {
        guard let checkpoint = attachment.checkpoint, let sequence = attachment.checkpointSequence else {
            screenFailed("\(serverName) sent no screen for this terminal.")
            return
        }
        do {
            try terminal.importWezTermCheckpoint(checkpoint, expectedSequence: sequence, adoptingServerGeometry: true)
            try await link.channel.acknowledgeCheckpoint(sequence)
        } catch {
            screenFailed(error.localizedDescription)
            return
        }
        screenFailures = 0
        terminal.setConnectionPending(false)
        state.phase = .live
        awaitsAgentRestore = !resumesQuietly
        resumesQuietly = false
        applyControl(attachment.controller, clientID: link.clientID)
        onEvent?(.transportAttached)
        attachedShell = attachment.shellPID
        let gapWasNoticeable = reconnectGap.reattached(grace: reconnectNoticeGrace)
        if let shell = doubtfulInputShell {
            doubtfulInputShell = nil
            if UncertainInput.isWorthSaying(shellChanged: shell != attachment.shellPID,
                                            gapWasNoticeable: gapWasNoticeable) {
                onEvent?(.runtimeNotice(UncertainInput.message))
            }
        }
        if !state.hasControl,
           RemotePaneState.takesControl(from: attachment.controller, clientID: link.clientID) {
            takeControl()
        }
    }

    /// An attachment without a screen is no use and would never be replaced, so it is dropped
    /// and another asked for.
    private func screenFailed(_ reason: String) {
        screenFailures += 1
        disconnect()
        guard screenFailures < Self.screenAttempts else {
            let message = "The screen of this terminal on \(serverName) could not be shown. \(reason) "
                + "Switch to another tab and back to try again."
            state.disconnected(.paused(message))
            terminal.setConnectionPending(false)
            onEvent?(.runtimeOperationFailed(TerminalSessionFailure(message: message)))
            return
        }
        let delay = screenRetryDelay(screenFailures - 1)
        screenRetry = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            self?.screenRetry = nil
            self?.onNeedsLink?()
        }
        paused(reason)
    }

    /// Reported when it starts. Every later failure of the same outage says nothing new.
    private func paused(_ reason: String) {
        let alreadyPaused: Bool
        if case .paused = state.phase { alreadyPaused = true } else { alreadyPaused = false }
        state.disconnected(.paused(reason))
        reconnectGap.dropped()
        dropHeldKeys()
        updateAvailability()
        showConnecting(reconnecting: true)
        if !alreadyPaused {
            onEvent?(.transportInterrupted("Paused: \(serverName) is not reachable. \(reason)"))
        }
    }

    private func showConnecting(reconnecting: Bool) {
        terminal.setConnectionPending(true, reconnecting: reconnecting)
    }

    private func applyControl(_ controller: NativeTerminalWire.Controller, clientID: UUID) {
        let had = state.hasControl
        state.control(controller, clientID: clientID)
        updateAvailability()
        guard state.hasControl else { return }
        if !had { outbound?.yield(.resize) }
        if let command = firstCommand, state.phase == .live {
            firstCommand = nil
            type(Data((command + "\r").utf8))
        }
        let waiting = heldKeys
        heldKeys = []
        takeoverExpiry?.cancel()
        for key in waiting { terminal.replayKeyEvent(key) }
    }

    private func updateAvailability() {
        terminal.acceptsUserInput = state.hasControl
        terminal.automaticallyResizesTerminal = state.hasControl
        terminal.setRemoteControlBanner(active: state.heldElsewhere) { [weak self] in self?.takeControl() }
    }

    private func type(_ input: Data) {
        guard let outbound else { return }
        if doubtfulInputShell == nil { doubtfulInputShell = attachedShell }
        inputInFlight += 1
        outbound.yield(.input(input))
    }

    private func send(_ message: Outbound, over channel: any RemoteTerminalChannel) async {
        defer {
            if case .input = message { inputInFlight = max(0, inputInFlight - 1) }
        }
        do {
            switch message {
            case .input(let data):
                try await channel.sendInput(data)
            case .resize:
                let fitted = terminal.fittedTerminalGeometry()
                let size = SessionHostGeometry.fit(columns: fitted.columns, rows: fitted.rows)
                let metrics = terminal.imageRenderingGeometry
                try await channel.resize(
                    columns: UInt16(clamping: size.columns), rows: UInt16(clamping: size.rows),
                    cellWidth: UInt16(clamping: max(1, Int((metrics.cellSize.width * metrics.displayScale).rounded()))),
                    cellHeight: UInt16(clamping: max(1, Int((metrics.cellSize.height * metrics.displayScale).rounded()))))
            case .takeControl:
                try await channel.setControl(true)
            }
        } catch {
            // A lost connection is reported by the channel as its next event. Anything else is
            // a refusal while attached, which only this pane can show.
            guard case .live = state.phase else { return }
            onEvent?(.runtimeNotice(error.localizedDescription))
        }
    }

    // MARK: View

    private func installViewHandlers() {
        terminal.onPersistentInput = { [weak self] data in
            guard let self, state.hasControl else { return }
            type(data)
        }
        terminal.onPersistentResize = { [weak self] _, _ in
            guard let self, state.hasControl else { return }
            outbound?.yield(.resize)
        }
        terminal.onOpenWebURL = { [weak self] url in self?.onEvent?(.openURL(url)) }
        terminal.onRemoteLink = { [weak self] link in self?.open(link: link) ?? false }
        terminal.onContentChanged = { [weak self] in self?.contentChangeHandler?() }
        terminal.onAgentActivity = { [weak self] report in self?.onEvent?(.agentActivity(report)) }
        terminal.onProgramStatus = { [weak self] report in self?.onEvent?(.programStatus(report)) }
        terminal.onPasteImage = { [weak self] in self?.pasteImage() ?? false }
        terminal.onKeyWithoutControl = { [weak self] event in self?.takeControl(for: event) ?? false }
        terminal.onKeyUpWithoutControl = { [weak self] event in self?.hold(release: event) ?? false }
        terminal.onMovedToWindow = { [weak self] in
            guard let self else { return }
            onVisibilityChanged?()
            guard link == nil else { return }
            // Looking at it again is asking for another try.
            if screenRetry == nil { screenFailures = 0 }
            onNeedsLink?()
        }
        terminal.onLeftWindow = { [weak self] in self?.onVisibilityChanged?() }
    }

    /// The path and address are the server's, so nothing is checked against this Mac's files.
    private func open(link: String) -> Bool {
        switch TerminalLinkRouter.remoteTarget(from: link) {
        case .web(let url): onEvent?(.openURL(url))
        case .path(let path): onEvent?(.openRemotePath(path, directory: terminal.currentWorkingDirectory?.path))
        case nil: return false
        }
        return true
    }

    private func takeControl(for event: NSEvent) -> Bool {
        guard state.heldElsewhere, !terminal.keyScrollsLocally(event),
              AutomaticRemoteControl.keyTakesControl(
                settingEnabled: UserDefaults.standard.bool(forKey: AutomaticRemoteControl.settingKey),
                anotherDeviceControls: true, commandHeld: event.modifierFlags.contains(.command))
        else { return false }
        if heldKeys.isEmpty {
            takeControl()
            takeoverExpiry = Task { [weak self] in
                do { try await Task.sleep(for: Self.takeoverWait) }
                catch { return }
                self?.heldKeys = []
            }
        }
        if heldKeys.count < Self.maximumHeldKeys { heldKeys.append(event) }
        return true
    }

    private func hold(release event: NSEvent) -> Bool {
        guard heldKeys.contains(where: { $0.type == .keyDown && $0.keyCode == event.keyCode }) else { return false }
        heldKeys.append(event)
        return true
    }

    private func dropHeldKeys() {
        takeoverExpiry?.cancel()
        heldKeys = []
    }

#if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
    /// So that a test run can paste an image without touching the person's clipboard.
    public func usePasteboardForTestRun(_ pasteboard: NSPasteboard) {
        self.pasteboard = pasteboard
    }
#endif

    /// The program on the server cannot read this Mac's clipboard, so the image goes to it and its
    /// path is typed. False when the clipboard holds no image, which leaves the paste as text.
    private func pasteImage() -> Bool {
        guard TerminalPasteboard.containsImage(in: pasteboard) else { return false }
        guard let link, state.hasControl else {
            onEvent?(.runtimeNotice("Take control of this terminal before pasting an image."))
            return true
        }
        let data: Data
        do {
            data = try TerminalPasteboard.imageData(in: pasteboard)
        } catch {
            onEvent?(.runtimeOperationFailed(TerminalSessionFailure(message: error.localizedDescription)))
            return true
        }
        Task { [weak self, upload = link.uploadImage] in
            do {
                let path = try await upload(data)
                try self?.insertLocalText(try TerminalImagePath.typed(path) + " ")
            } catch {
                self?.onEvent?(.runtimeOperationFailed(TerminalSessionFailure(
                    message: "The image was not pasted. \(error.localizedDescription)")))
            }
        }
        return true
    }

    /// Text with a picture it refers to. The picture goes to the server first, and `body` is
    /// given the path it has there.
    public func insert(image: Data, body: @escaping @MainActor (_ path: String) -> String) async throws {
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard let link, state.hasControl else { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        let path = try await link.uploadImage(image)
        // Someone who backed out while it was on its way does not want it typed.
        try Task.checkCancellation()
        try insertLocalText(body(path))
    }

    public var canInsertText: Bool { isRunning && state.hasControl }

    // MARK: What the server lists

    /// Takes in the server's description of this session. It covers panes that are not attached,
    /// and what an agent was doing before this one attached.
    public func apply(listing session: AccountSession) {
        if let directory = session.directory {
            let url = URL(fileURLWithPath: directory).standardizedFileURL
            if url != terminal.currentWorkingDirectory {
                terminal.currentWorkingDirectory = url
                onEvent?(.workingDirectoryChanged(url))
            }
        }
        listedProcess = session.process
        // While attached the pane reads these from the output itself.
        let attached = state.phase == .live
        if !attached, let title = session.title, title != listedTitle {
            listedTitle = title
            onEvent?(.titleChanged(title))
        }
        reportAgent(session, attached: attached)
    }

    private func reportAgent(_ session: AccountSession, attached: Bool) {
        let previous = listedAgent
        var listed: (agent: String, state: AccountSession.AgentState)?
        if let agent = session.agent, let state = session.agentState { listed = (agent, state) }
        listedAgent = listed
        let restoring = awaitsAgentRestore
        awaitsAgentRestore = false
        if attached && !restoring { return }
        guard listed?.agent != previous?.agent || listed?.state != previous?.state || restoring else { return }
        let activity: AgentActivity
        switch listed?.state {
        case .working: activity = .working
        case .awaitingInput: activity = .awaitingInput
        case .idle: activity = .ready
        // A turn that ended before this pane was open is nothing new to tell about.
        case .finished: activity = previous == nil ? .ready : .finished
        case nil:
            guard previous != nil else { return }
            activity = .exited
        }
        guard let agent = listed?.agent ?? previous?.agent else { return }
        onEvent?(.serverAgentStatus(AgentActivityReport(agent: agent, activity: activity),
                                    isRestoration: restoring || previous == nil))
    }

    // MARK: TerminalProcessSession

    public var isRunning: Bool { !isEnded }
    public var isTransportAttached: Bool { state.phase == .live }
    public var survivesApplicationTermination: Bool { true }
    /// As of the server's last list, so that closing a busy terminal asks first.
    public var activeForegroundProcessName: String? { isRunning ? listedProcess : nil }

    public func terminalView() -> NSView { terminal }
    /// The server starts the shell; connecting is what starts this.
    public func start() throws {}
    public func resize(columns: Int, rows: Int) { outbound?.yield(.resize) }
    public func focus() { terminal.focusWhenPossible() }
    public func showFind() { terminal.showFindBar() }
    public func revealMatch(_ text: String, occurrenceFromEnd: Int) {
        terminal.revealMatch(text, occurrenceFromEnd: occurrenceFromEnd)
    }
    public func terminate() { detach() }
    public func detach() {
        screenRetry?.cancel()
        screenRetry = nil
        disconnect()
    }

    public func insertLocalText(_ text: String) throws {
        guard isRunning else { throw TerminalRemoteSessionError.notRunning }
        guard state.hasControl else { throw TerminalRemoteSessionError.inputTemporarilyUnavailable }
        outbound?.yield(.input(try terminal.pasteBytes(for: text)))
    }

    public func apply(runtimeConfiguration: TerminalRuntimeConfiguration) {
        terminal.apply(runtimeConfiguration: runtimeConfiguration)
        // A new font changes how many cells fit, which the server has to hear about.
        if state.hasControl { outbound?.yield(.resize) }
    }

    public func contentSnapshot(maximumCharacters: Int) -> String {
        terminal.renderedText(maximumCharacters: maximumCharacters)
    }

    public func searchableText(maximumCharacters: Int) -> String {
        terminal.searchableText(maximumCharacters: maximumCharacters)
    }

    public func setContentChangeHandler(_ handler: (@MainActor () -> Void)?) { contentChangeHandler = handler }
    public func setPaneActive(_ isActive: Bool) { terminal.setPaneActive(isActive) }
}

extension RemoteTerminalSession: @preconcurrency LocalProcessTerminalViewDelegate {
    public func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    public func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        onEvent?(.titleChanged(title))
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        guard let url = TerminalWorkingDirectoryNormalizer.normalize(directory) else { return }
        terminal.currentWorkingDirectory = url
        onEvent?(.workingDirectoryChanged(url))
    }

    public func processTerminated(source: TerminalView, exitCode: Int32?) {}
}

/// The path of a pasted image, as typed into the terminal.
enum TerminalImagePath {
    private static let plain = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._-")

    /// Backslash-escaped, the way a file dragged into a terminal arrives, which agents recognise
    /// as a file. A path holding control characters would type them into the shell, so it is refused.
    static func typed(_ path: String) throws -> String {
        guard path.hasPrefix("/"),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
        else { throw RemoteError.invalidMessage }
        return path.map { plain.contains($0) || !$0.isASCII ? String($0) : "\\\($0)" }.joined()
    }
}
