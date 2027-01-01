import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import Observation

/// One window's view of the account: what is selected, which tabs are open and their live
/// terminals. The workspaces themselves belong to `AccountModel`.
@MainActor
@Observable
final class SceneModel {
    struct OpenedTerminal: Sendable {
        let channel: any TerminalChannel
        /// The id the server's terminal owner knows this device by.
        let clientID: UUID
    }

    let id = UUID()
    var account: AccountModel?
    /// Stands in for a server's terminals in fixtures and tests.
    @ObservationIgnored var terminalOpener: (@MainActor (TerminalRoute) async -> OpenedTerminal?)?

    var path: [CompanionRoute] = [] {
        didSet {
            guard let destination = path.last else { return }
            let tabID: UUID?
            let workspaceID: UUID?
            let groupID: UUID?
            switch destination {
            case .terminal(let route):
                tabID = route.tabID; workspaceID = route.workspaceID; groupID = route.groupID
            case .browser(let route):
                tabID = route.tabID; workspaceID = route.workspaceID; groupID = route.groupID
            case .conversation(let route):
                tabID = route.tabID; workspaceID = route.workspaceID; groupID = route.groupID
            }
            guard let tabID, let workspaceID, let groupID else { return }
            // Opening from the inbox pushes a route past the workspace view, so the choice is saved
            // here as well.
            if projection?.workspaces.contains(where: { $0.id.rawValue == workspaceID }) == true {
                let selection = PaneSelection(groupID: TabGroupID(rawValue: groupID), tabID: TabID(rawValue: tabID))
                let workspace = WorkspaceID(rawValue: workspaceID)
                if paneSelections.selection(for: workspace) != selection { selectPane(selection, for: workspace) }
            }
            var recent = recentSessionTabIDs
            recent.removeAll { $0.rawValue == tabID }
            recent.insert(TabID(rawValue: tabID), at: 0)
            recentSessionTabIDs = Array(recent.prefix(32))
        }
    }
    var sheet: CompanionSheet?
    var selectedWorkspaceID: UUID?
    var secondaryTerminal: TerminalRoute?
    var errorMessage: String?
    var terminalStates: [TerminalSurfaceID: TerminalSurfaceState] = [:]
    /// The tab the workspace view is showing, when no route is pushed over it.
    var shownWorkspaceTab: UUID?
    /// A tab the workspace view should move to; a wide layout keeps its own per-pane choice.
    var requestedTab: PaneSelection?
    private(set) var recentSessionTabIDs: [TabID] = []
    @ObservationIgnored let paneSelections: PaneSelectionStore
    /// Bumped on every write, so views read the store as observable state instead of keeping a copy.
    private(set) var paneSelectionRevision = 0

    init(account: AccountModel? = nil, paneSelections: PaneSelectionStore = PaneSelectionStore()) {
        self.account = account
        self.paneSelections = paneSelections
    }

    var projection: RemoteWorkspaceProjection? { account?.projection }

    var onScreenTab: UUID? {
        guard let last = path.last else { return shownWorkspaceTab }
        return last.tabID
    }

    // MARK: Routes

    func terminalRoute(for tab: RemoteTabProjection, groupID: TabGroupID, workspaceID: WorkspaceID) -> TerminalRoute? {
        guard tab.kind == .terminal, let sessionID = tab.terminalSessionID?.rawValue,
              let account, let serverID = account.serverID(forTab: tab.id.rawValue) else { return nil }
        return TerminalRoute(connectionID: account.connectionID(forServer: serverID), workspaceID: workspaceID.rawValue,
                             groupID: groupID.rawValue, tabID: tab.id.rawValue, sessionID: sessionID, title: tab.title)
    }

    func browserRoute(for tab: RemoteTabProjection, groupID: TabGroupID, workspaceID: WorkspaceID) -> BrowserRoute? {
        guard tab.kind == .browser, let account,
              let serverID = account.serverID(forTab: tab.id.rawValue) else { return nil }
        return BrowserRoute(connectionID: account.connectionID(forServer: serverID), workspaceID: workspaceID.rawValue,
                            groupID: groupID.rawValue, tabID: tab.id.rawValue, title: tab.title, url: tab.browserURL)
    }

    func conversationRoute(for tab: RemoteTabProjection) -> ConversationRoute? {
        guard tab.kind == .conversation else { return nil }
        return account?.conversationRoute(tabID: tab.id.rawValue)
    }

    func conversations(for serverID: String) -> CompanionConversationServer? {
        account?.conversationServer(serverID)
    }

    /// The tab's conversation as the account has it now. A screen is pushed with the route as it was
    /// then, before a folder or conversation had been chosen.
    func currentConversationRoute(_ route: ConversationRoute) -> ConversationRoute {
        route.tabID.flatMap { account?.conversationRoute(tabID: $0) } ?? route
    }

    func showConversation(_ route: ConversationRoute) {
        path = [.conversation(route)]
    }

    func paneServerLabel(forTab tabID: TabID) -> String? {
        account?.paneServerLabel(account?.serverID(forTab: tabID.rawValue))
    }

    /// What to say on a pane whose server cannot serve it, or nil when it can.
    func serverProblem(_ serverID: String) -> String? {
        guard let account else { return nil }
        switch account.state(of: serverID) {
        case .unknown, .online: return nil
        case .offline: return "Can't reach \(account.serverName(serverID)) right now, retrying"
        case .needsUpdate: return "\(account.serverName(serverID)) needs an update"
        }
    }

    // MARK: Pane selection

    func paneSelection(for workspaceID: WorkspaceID) -> PaneSelection? {
        _ = paneSelectionRevision
        return paneSelections.selection(for: workspaceID)
    }

    func paneTab(openingPane group: RemoteTabGroupProjection, in workspaceID: WorkspaceID) -> RemoteTabProjection? {
        paneSelections.tab(openingPane: group, in: workspaceID)
    }

    func resolvedPaneSelection(in workspace: RemoteWorkspaceItem)
        -> (RemoteTabGroupProjection, RemoteTabProjection)? {
        _ = paneSelectionRevision
        return paneSelections.resolve(in: workspace)
    }

    func selectPane(_ selection: PaneSelection, for workspaceID: WorkspaceID) {
        paneSelections.select(selection, for: workspaceID)
        paneSelectionRevision += 1
    }

    /// Saves what the compact layout has on screen, however it got there.
    func rememberOnScreen(_ selection: PaneSelection, in workspaceID: WorkspaceID) {
        guard paneSelections.selection(for: workspaceID) != selection else { return }
        selectPane(selection, for: workspaceID)
    }

    func navigateToWorkspace(_ workspaceID: UUID) {
        selectedWorkspaceID = workspaceID
        if let current = path.last {
            switch current {
            case .terminal(let route) where route.workspaceID == workspaceID: return
            case .browser(let route) where route.workspaceID == workspaceID: return
            case .conversation(let route) where route.workspaceID == workspaceID: return
            default: break
            }
        }
        path.removeAll()
    }

    /// Takes in a new copy of the workspaces: whatever another device closed goes from here too.
    func layoutDidChange() {
        guard let projection, let account else { return }
        let tabs = projection.workspaces.flatMap(\.groups).flatMap(\.tabs)
        pruneInboxMarks(tabs)
        let tabIDs = Set(tabs.map(\.id.rawValue))
        path.removeAll { route in
            guard let tabID = route.tabID else { return false }
            return !tabIDs.contains(tabID)
        }
        if let selectedWorkspaceID, !projection.workspaces.contains(where: { $0.id.rawValue == selectedWorkspaceID }) {
            self.selectedWorkspaceID = nil
        }
        if let secondary = secondaryTerminal, !tabIDs.contains(secondary.tabID) { secondaryTerminal = nil }
        for (id, route) in screenRoutes where !tabIDs.contains(route.tabID) { screenRoutes[id] = nil }
        for server in account.servers {
            TerminalDraftStore.shared.pruneClosedTerminals(for: account.connectionID(forServer: server.id),
                                                           projection: projection)
        }
        reconcileTerminals()
    }

    // MARK: Inbox

    /// Rows the user read or swiped away, with the tab's activity and activity date then. A mark
    /// ends when the agent does something new.
    private struct InboxMark {
        let activity: AgentActivity?
        let date: Date?

        init(_ tab: RemoteTabProjection) {
            activity = tab.agentActivity
            date = tab.agentActivityDate
        }

        func applies(to tab: RemoteTabProjection) -> Bool {
            if (tab.agentActivityDate ?? .distantPast) > (date ?? .distantPast) { return false }
            switch tab.agentActivity {
            case .ready, .exited, nil: return true
            case .working, .finished, .awaitingInput: return tab.agentActivity == activity
            }
        }
    }
    private var readInboxRows: [TabID: InboxMark] = [:]
    private var dismissedInboxRows: [TabID: InboxMark] = [:]

    func markInboxRowRead(_ tab: RemoteTabProjection) { readInboxRows[tab.id] = InboxMark(tab) }
    func dismissInboxRow(_ tab: RemoteTabProjection) { dismissedInboxRows[tab.id] = InboxMark(tab) }
    func isInboxRowRead(_ tab: RemoteTabProjection) -> Bool { readInboxRows[tab.id]?.applies(to: tab) == true }
    func isInboxRowDismissed(_ tab: RemoteTabProjection) -> Bool {
        dismissedInboxRows[tab.id]?.applies(to: tab) == true
    }

    func pruneInboxMarks(_ tabs: [RemoteTabProjection]) {
        let byID = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        readInboxRows = readInboxRows.filter { id, mark in byID[id].map(mark.applies) ?? false }
        dismissedInboxRows = dismissedInboxRows.filter { id, mark in byID[id].map(mark.applies) ?? false }
    }

    // MARK: Which terminals are on screen

    /// Terminals a pushed terminal screen is showing.
    private var screenRoutes: [TerminalSurfaceID: TerminalRoute] = [:]
    /// Terminals the panes of a workspace view are showing, by view.
    private var paneRoutes: [UUID: [TerminalRoute]] = [:]
    private(set) var isSceneActive = true

    private final class LiveTerminal {
        let token = UUID()
        var channel: (any TerminalChannel)?
        var clientID: UUID?
        var task: Task<Void, Never>?
    }
    /// Replaces the server upload in tests.
    @ObservationIgnored var imageUploader: (@MainActor (Data, TerminalRoute) async throws -> String)?
    @ObservationIgnored var browserTunnels: [UUID: AccountBrowserTunnel] = [:]
    /// Process-wide, not per scene: only one live view may use a browser profile.
    @ObservationIgnored var browserProfileStores: BrowserProfileStores { .shared }
    @ObservationIgnored private var liveTerminals: [TerminalSurfaceID: LiveTerminal] = [:]
    @ObservationIgnored private var recentTerminalStates: [TerminalSurfaceID: TerminalSurfaceState] = [:]
    @ObservationIgnored private var recentTerminalOrder: [TerminalSurfaceID] = []

    var configuredWorkspaceTerminalIDs: Set<TerminalSurfaceID> {
        Set(paneRoutes.values.joined().map(\.id))
    }

    var liveTerminalIDs: Set<TerminalSurfaceID> { Set(liveTerminals.keys) }

    func configureVisibleWorkspaceTerminals(_ routes: [TerminalRoute], ownerID: UUID) {
        paneRoutes[ownerID] = routes
        reconcileTerminals()
    }

    func clearVisibleWorkspaceTerminals(ownerID: UUID) {
        paneRoutes[ownerID] = nil
        reconcileTerminals()
    }

    func attach(_ route: TerminalRoute) {
        screenRoutes[route.id] = route
        reconcileTerminals()
    }

    func detach(_ route: TerminalRoute) {
        screenRoutes[route.id] = nil
        reconcileTerminals()
    }

    /// Drops the connection and opens another, for a screen that has to be restored from scratch.
    func refreshTerminal(_ route: TerminalRoute) {
        closeTerminal(route.id)
        reconcileTerminals()
    }

    func retryTerminal(_ route: TerminalRoute) {
        terminalStates[route.id]?.clearRestoreFailure()
        refreshTerminal(route)
    }

    private var desiredTerminals: [TerminalSurfaceID: TerminalRoute] {
        var desired = screenRoutes
        for route in paneRoutes.values.joined() { desired[route.id] = route }
        return desired
    }

    private func reconcileTerminals() {
        let desired = isSceneActive ? desiredTerminals : [:]
        for id in liveTerminals.keys where desired[id] == nil { closeTerminal(id) }
        for (id, route) in desired where liveTerminals[id] == nil { openTerminal(route) }
        for (id, route) in desired { terminalStates[id]?.route = route }
    }

    private func openTerminal(_ route: TerminalRoute) {
        let state = terminalStates[route.id] ?? recentTerminalStates.removeValue(forKey: route.id)
            ?? TerminalSurfaceState(route: route)
        recentTerminalOrder.removeAll { $0 == route.id }
        state.route = route
        state.prepareForReattachment()
        if account?.claimLaunched(route.sessionID) == true { state.expectLaunchControl() }
        terminalStates[route.id] = state
        let live = LiveTerminal()
        liveTerminals[route.id] = live
        live.task = Task { [weak self] in
            guard let opened = await self?.makeChannel(route) else {
                self?.terminalFailed(route.id, token: live.token, "That server is no longer part of this account.")
                return
            }
            guard self?.liveTerminals[route.id]?.token == live.token else {
                await opened.channel.close()
                return
            }
            live.channel = opened.channel
            live.clientID = opened.clientID
            await DiagnosticsLog.shared.record(category: "terminal", "attaching",
                                               detail: "session=\(DiagnosticsLog.short(route.sessionID))")
            let events = opened.channel.events
            for await event in events {
                guard let self, liveTerminals[route.id]?.token == live.token else { return }
                await apply(event, to: route.id, clientID: opened.clientID)
            }
        }
    }

    private func makeChannel(_ route: TerminalRoute) async -> OpenedTerminal? {
        if let terminalOpener { return await terminalOpener(route) }
        guard let client = account?.client(for: route.serverID) else { return nil }
        return OpenedTerminal(channel: await client.terminal(session: route.sessionID), clientID: client.clientID)
    }

    private func closeTerminal(_ id: TerminalSurfaceID) {
        guard let live = liveTerminals.removeValue(forKey: id) else { return }
        live.task?.cancel()
        if let channel = live.channel { Task { await channel.close() } }
        cacheTerminalSurface(id)
    }

    private func cacheTerminalSurface(_ id: TerminalSurfaceID) {
        guard let state = terminalStates.removeValue(forKey: id), state.checkpoint != nil else { return }
        state.prepareForReattachment()
        recentTerminalStates[id] = state
        recentTerminalOrder.removeAll { $0 == id }
        recentTerminalOrder.append(id)
        while recentTerminalOrder.count > 8 || recentTerminalStates.values.reduce(0, {
            $0 + ($1.checkpoint?.count ?? 0) + $1.bufferedOutputBytes
        }) > 32 * 1_024 * 1_024 {
            guard let oldest = recentTerminalOrder.first else { break }
            recentTerminalOrder.removeFirst()
            recentTerminalStates.removeValue(forKey: oldest)
        }
    }

    func composerDraft(for route: TerminalRoute) -> TerminalComposerDraft {
        TerminalDraftStore.shared.draft(for: route)
    }

    func terminalPreviewState(for route: TerminalRoute) -> TerminalSurfaceState? {
        terminalStates[route.id] ?? recentTerminalStates[route.id]
    }

    private func terminalFailed(_ id: TerminalSurfaceID, token: UUID, _ message: String) {
        guard liveTerminals[id]?.token == token else { return }
        terminalStates[id]?.nativeConnectionInterrupted()
        terminalStates[id]?.recordRestoreFailure(message)
    }

    private func apply(_ event: AccountTerminal.Event, to id: TerminalSurfaceID, clientID: UUID) async {
        guard let state = terminalStates[id] else { return }
        switch event {
        case .attached(let attachment):
            guard let checkpoint = attachment.checkpoint, let sequence = attachment.checkpointSequence else {
                state.recordRestoreFailure("The server sent no screen for this terminal. Retry.")
                return
            }
            state.clearRestoreFailure()
            if state.inputDoubt.attached(shellPID: attachment.shellPID) {
                state.inputNotice = TerminalInputDoubt.message
                await DiagnosticsLog.shared.record(category: "terminal", "input may not have arrived")
            }
            state.presentNativeCheckpoint(checkpoint, sequence: sequence, generation: UUID())
            state.applyNativeControl(attachment.controller, ownClient: clientID)
        case .output(let bytes):
            state.inputDoubt.outputArrived()
            append(to: state) { try state.appendNativeOutput(bytes) }
        case .geometry(let columns, let rows):
            append(to: state) { try state.appendNativeGeometry(columns: Int(columns), rows: Int(rows)) }
        case .control(let controller, let rejected):
            state.applyNativeControl(controller, ownClient: clientID, rejected: rejected)
            if rejected { errorMessage = RemoteError.controlDenied.localizedDescription }
            await sendAcceptedInput(state.route)
        case .reconnecting(let reason):
            state.inputDoubt.dropped()
            state.nativeConnectionInterrupted()
            await DiagnosticsLog.shared.record(category: "terminal", "reconnecting", detail: reason)
        case .ended(let reason):
            state.nativeConnectionInterrupted()
            state.recordRestoreFailure(reason)
            await DiagnosticsLog.shared.record(category: "terminal", "ended", detail: reason)
        }
    }

    /// Output that no view is taking piles up; past the limit the screen is restored again.
    private func append(to state: TerminalSurfaceState, _ update: () throws -> Void) {
        guard !state.isAwaitingCheckpoint else { return }
        do { try update() }
        catch RemoteError.terminalOutputBehind {
            restoreAgain(state.route)
        } catch {
            state.recordRestoreFailure(error.localizedDescription)
        }
    }

    /// The screen on this device no longer matches the server's. One automatic restore follows a
    /// good one; a second in quick succession waits for the person to retry.
    func restoreAgain(_ route: TerminalRoute) {
        guard let state = terminalStates[route.id] else { return }
        if state.suspendNativeForCheckpoint() {
            refreshTerminal(state.route)
        } else {
            state.recordRestoreFailure("The screen could not keep up with this terminal. Retry to reload it.")
        }
    }

    func checkpointImported(_ route: TerminalRoute, revision: Int) async {
        guard let live = liveTerminals[route.id], let channel = live.channel, let clientID = live.clientID,
              let state = terminalStates[route.id],
              let sequence = state.beginNativeCheckpointAcknowledgment(revision: revision) else { return }
        do {
            try await channel.acknowledgeCheckpoint(sequence)
            guard liveTerminals[route.id]?.token == live.token, state.checkpointRevision == revision else { return }
            state.finishNativeCheckpoint(ownClient: clientID)
            if state.needsControlBack { await requestControl(.takeover, route: route, automatic: true) }
        } catch let failure as RemoteError where failure == .terminalOutputBehind || failure == .disconnected {
            // The channel reattaches by itself and sends another screen.
        } catch {
            guard liveTerminals[route.id]?.token == live.token, state.checkpointRevision == revision else { return }
            state.recordRestoreFailure(error.localizedDescription)
        }
    }

    // MARK: Terminal screens

    func setSecondaryTerminal(_ route: TerminalRoute?) {
        let previous = secondaryTerminal
        secondaryTerminal = route
        if let previous, previous.id != route?.id { detach(previous) }
    }

    func terminalScreenRoutes(_ primary: TerminalRoute, includesSecondary: Bool) -> [TerminalRoute] {
        let secondary = includesSecondary ? secondaryTerminal : nil
        return [primary] + (secondary.map { $0.id != primary.id ? [$0] : [] } ?? [])
    }

    func selectPrimaryTerminal(_ route: TerminalRoute, replacing previous: TerminalRoute) {
        if secondaryTerminal?.id == route.id { secondaryTerminal = previous }
        if case .terminal = path.last { path[path.count - 1] = .terminal(route) }
        attach(route)
        if secondaryTerminal?.id != previous.id { detach(previous) }
    }

    func terminalScreenDidDisappear(_ route: TerminalRoute, secondary: TerminalRoute?, includesSecondary: Bool) {
        let presented: Set<TerminalSurfaceID> = if case .terminal(let visible) = path.last {
            Set(terminalScreenRoutes(visible, includesSecondary: includesSecondary).map(\.id))
        } else { [] }
        for value in [route, secondary].compactMap(\.self) where !presented.contains(value.id) {
            detach(value)
        }
    }

    // MARK: Input and control

    func sendInput(_ data: Data, route: TerminalRoute) async {
        do {
            guard let channel = liveTerminals[route.id]?.channel, let state = terminalStates[route.id],
                  state.ownsControl, !state.isControlRequestPending else { throw RemoteError.controlDenied }
            try await transmit(data, over: channel, state: state)
        } catch { errorMessage = error.localizedDescription }
    }

    /// Keys typed in a terminal view. With Take control automatically off this is `sendInput`.
    /// - Parameter asksForControl: false for a key release or repeat, which goes with a held press
    ///   but does not start a takeover.
    func sendTypedInput(_ data: Data, route: TerminalRoute, takesControlAutomatically: Bool,
                        asksForControl: Bool = true) async {
        guard let state = terminalStates[route.id] else { return }
        guard takesControlAutomatically else {
            if state.ownsControl, !state.isAwaitingCheckpoint { await sendInput(data, route: route) }
            return
        }
        switch state.receiveTypedInput(data, asksForControl: asksForControl) {
        case .send(let bytes):
            await sendInput(bytes, route: route)
        case .requestControl:
            await requestControl(.takeover, route: route, automatic: true)
        case .held, .dropped:
            break
        }
    }

    /// Take control automatically: a terminal this device opens takes control once.
    func takeControlOnView(_ route: TerminalRoute, takesControlAutomatically: Bool) async {
        guard takesControlAutomatically, let state = terminalStates[route.id], state.takesControlOnView else { return }
        await requestControl(.takeover, route: route, automatic: true)
    }

    static let heldInputTimeout: Duration = .seconds(5)

    /// A request the server never answers must not leave keys waiting to be sent much later.
    private func expireControlRequest(_ state: TerminalSurfaceState) {
        let serial = state.controlRequestSerial
        Task { [weak state] in
            try? await Task.sleep(for: Self.heldInputTimeout)
            state?.expireControlRequest(serial: serial)
        }
    }

    private func sendAcceptedInput(_ route: TerminalRoute) async {
        guard let bytes = terminalStates[route.id]?.releaseAcceptedInput() else { return }
        await sendInput(bytes, route: route)
    }

    func requestControl(_ action: ControlAction, route: TerminalRoute, automatic: Bool = false) async {
        guard action != .renew, let state = terminalStates[route.id], !state.isAwaitingCheckpoint,
              !state.isControlRequestPending else { return }
        guard let channel = liveTerminals[route.id]?.channel else {
            state.controlRequestFailed()
            errorMessage = TerminalComposerError.connectionUnavailable.localizedDescription
            return
        }
        if !automatic { state.beginUserControlRequest(supersedesHeldInput: true) }
        state.beginNativeControlRequest(take: action != .release)
        expireControlRequest(state)
        await DiagnosticsLog.shared.record(category: "control", "requested \(action)",
                                           detail: "session=\(DiagnosticsLog.short(route.sessionID))")
        do {
            try await channel.setControl(action != .release)
        } catch {
            state.nativeControlWasDenied()
            state.controlRequestFailed()
            errorMessage = RemoteError.controlDenied.localizedDescription
        }
    }

    private func transmit(_ bytes: Data, over channel: any TerminalChannel,
                          state: TerminalSurfaceState) async throws {
        state.inputDoubt.willSend()
        defer { state.inputDoubt.didSend() }
        try await channel.sendInput(bytes)
    }

    func insertComposedText(_ text: String, appendReturn: Bool, route: TerminalRoute) async throws {
        guard let state = terminalStates[route.id], state.ownsControl, !state.isAwaitingCheckpoint else {
            throw TerminalComposerError.requiresControl
        }
        guard let channel = liveTerminals[route.id]?.channel else { throw TerminalComposerError.connectionUnavailable }
        let bytes = try TerminalComposerDraft.pasteBytes(text, bracketed: state.bracketedPasteMode,
                                                         appendReturn: appendReturn)
        // One input message keeps paste delimiters, text and optional Return together.
        try await transmit(bytes, over: channel, state: state)
        state.resumeFollowingOutput()
    }

    func resize(_ geometry: NativeTerminalResize, route: TerminalRoute) async {
        guard let channel = liveTerminals[route.id]?.channel, let state = terminalStates[route.id],
              state.ownsControl, !state.isAwaitingCheckpoint else { return }
        do {
            try await channel.resize(columns: geometry.columns, rows: geometry.rows,
                                     cellWidth: geometry.cellWidth, cellHeight: geometry.cellHeight)
        } catch {
            if state.ownsControl { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Lifecycle

    /// How long the connection stays up after the app leaves the screen. It is shorter than the
    /// background time iOS gives, so the teardown always runs before the app is suspended.
    static let backgroundGracePeriod: Duration = .seconds(20)
    @ObservationIgnored var backgroundGraceSleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    @ObservationIgnored var beginBackgroundTime: @MainActor (_ expired: @escaping @MainActor () -> Void)
        -> @MainActor () -> Void = UIKitBackgroundTime.begin
    @ObservationIgnored private var backgroundGrace: BackgroundGrace?
    private struct BackgroundGrace {
        let id = UUID()
        var timer: Task<Void, Never>?
        var endBackgroundTime: (@MainActor () -> Void)?
    }
    var isInBackgroundGrace: Bool { backgroundGrace != nil }

    func sceneDidEnterBackground() async {
        guard isSceneActive, backgroundGrace == nil else { return }
        var grace = BackgroundGrace()
        let graceID = grace.id
        grace.endBackgroundTime = beginBackgroundTime { [weak self] in
            Task { await self?.endBackgroundGrace(graceID) }
        }
        let sleep = backgroundGraceSleep
        grace.timer = Task { [weak self] in
            do { try await sleep(Self.backgroundGracePeriod) } catch { return }
            await self?.endBackgroundGrace(graceID)
        }
        backgroundGrace = grace
    }

    func sceneDidBecomeActive() async {
        if let grace = backgroundGrace {
            backgroundGrace = nil
            grace.timer?.cancel()
            grace.endBackgroundTime?()
        }
        await setSceneActive(true)
    }

    private func endBackgroundGrace(_ graceID: UUID) async {
        guard let grace = backgroundGrace, grace.id == graceID else { return }
        backgroundGrace = nil
        grace.timer?.cancel()
        await setSceneActive(false)
        grace.endBackgroundTime?()
    }

    func setSceneActive(_ active: Bool) async {
        isSceneActive = active
        reconcileTerminals()
        await account?.setActive(active, scene: id)
    }

    /// Lets go of everything belonging to the account, before it is replaced or signed out.
    func reset() {
        for id in Array(liveTerminals.keys) { closeTerminal(id) }
        screenRoutes = [:]
        paneRoutes = [:]
        terminalStates = [:]
        recentTerminalStates = [:]
        recentTerminalOrder = []
        recentSessionTabIDs = []
        readInboxRows = [:]
        dismissedInboxRows = [:]
        path = []
        sheet = nil
        selectedWorkspaceID = nil
        secondaryTerminal = nil
        account = nil
    }
}
