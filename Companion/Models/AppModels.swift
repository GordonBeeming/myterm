import Foundation
import ImageIO
import MyTermCore
import MyTermRemote
import Observation
import SwiftTerm
import UIKit

enum ConnectionPhase: Equatable, Sendable {
    case disconnected
    case connecting
    case transportOnline
    case authenticating
    case online
    case failed(String)

    var hasFailed: Bool {
        if case .failed = self { return true }
        return false
    }

    /// Nothing is in flight and nothing will arrive until something reconnects.
    var isDown: Bool { self == .disconnected || hasFailed }

    /// The phase without a failure's message, which is safe for the diagnostics log.
    var traceName: String {
        switch self {
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .transportOnline: "transport"
        case .authenticating: "authenticating"
        case .online: "online"
        case .failed: "failed"
        }
    }

    var title: String {
        switch self {
        case .disconnected: "Offline"
        case .connecting: "Connecting"
        case .transportOnline: "Relay connected"
        case .authenticating: "Verifying Mac"
        case .online: "Online"
        case .failed: "Connection failed"
        }
    }

    /// The relay has answered in this phase, which proves the internet works.
    var provesRelayAnswered: Bool {
        switch self {
        case .transportOnline, .authenticating, .online: true
        case .disconnected, .connecting, .failed: false
        }
    }

    /// The title to show while this device has no network. A relay error cannot tell "this device
    /// is offline" from "the relay or the Mac is down", so the device's own state decides.
    func title(deviceOffline: Bool) -> String {
        deviceOffline && self != .online ? "No internet connection" : title
    }

    /// True while a probe is still in flight, so a caller can wait for an answer rather than read
    /// a not-yet-online host as unreachable.
    var isSettling: Bool {
        switch self {
        case .connecting, .transportOnline, .authenticating: true
        case .disconnected, .online, .failed: false
        }
    }
}

struct SavedConnectionID: Hashable, Sendable {
    let relayOrigin: String
    let accountID: UUID
    let hostID: UUID

    init(relayOrigin: String, accountID: UUID, hostID: UUID) {
        self.relayOrigin = relayOrigin
        self.accountID = accountID
        self.hostID = hostID
    }

    init(_ host: SavedHostDescriptor) {
        self.init(relayOrigin: host.relay.canonicalOrigin,
                  accountID: host.accountID, hostID: host.hostID)
    }

    /// A stable string for this connection, for use as a dictionary key in stored preferences.
    /// `relayOrigin` is already canonical, so the same pairing produces the same key every launch.
    var storageKey: String {
        "\(relayOrigin)|\(accountID.uuidString.lowercased())|\(hostID.uuidString.lowercased())"
    }
}

extension SavedHostDescriptor {
    var connectionID: SavedConnectionID { SavedConnectionID(self) }

    func serverPickerTitle(displayName: String, matching otherPairings: [SavedHostDescriptor]) -> String {
        guard otherPairings.count > 1 else { return displayName }
        var parts = [displayName, relay.canonicalOrigin]
        let sameRelay = otherPairings.filter { $0.relay.canonicalOrigin == relay.canonicalOrigin }
        if sameRelay.count > 1 {
            if name != displayName { parts.append(name) }
            let sameOriginalName = sameRelay.filter { $0.name == name }
            if sameOriginalName.count > 1 {
                parts.append(hostID.uuidString)
                if sameOriginalName.filter({ $0.hostID == hostID }).count > 1 {
                    parts.append(accountID.uuidString)
                }
            }
        }
        return parts.joined(separator: " · ")
    }
}

/// What came of sending diagnostics to the Mac.
///
/// The upload used to return nothing and write its outcome into the log it had just sent, which
/// left the button looking inert whether it worked, was refused, or was never attempted.
enum DiagnosticsUploadOutcome: Equatable {
    case sent(bytes: Int)
    case notConnected
    case nothingRecorded
    case failed(String)

    var message: String {
        switch self {
        case .sent(let bytes):
            "Sent \(bytes.formatted(.byteCount(style: .file))) to the Mac."
        case .notConnected:
            "Open a Mac, then send from its Settings."
        case .nothingRecorded:
            "Nothing recorded yet, so there is nothing to send."
        case .failed(let reason):
            // An older Mac rejects the upload outright, which is worth seeing verbatim rather
            // than flattened into "failed".
            "Could not send: \(reason)"
        }
    }

    var isFailure: Bool {
        switch self {
        case .sent: false
        case .notConnected, .nothingRecorded, .failed: true
        }
    }
}

/// How long to wait before the next reconnect, and when to stop trying.
///
/// Kept apart from `SceneModel` so the rules can be read and tested without a relay: the loop this
/// replaced was invisible in every test and only showed up in a shipped build.
enum ReconnectBackoff {
    /// How long a connection has to last before it counts as having worked.
    ///
    /// `.online` is emitted the moment the companion's own hello acknowledgement goes out, before
    /// the Mac has answered anything, so reaching it is not evidence of a usable session. Treating
    /// it as one let a connection that died on arrival reset the backoff every time, which pinned
    /// the delay at one second indefinitely.
    static let stabilityWindow: Duration = .seconds(10)

    /// How long to keep retrying a connection that never stabilises. An app left open overnight
    /// still recovers, but a host that fails every attempt stops being hammered for ever.
    static let giveUpAfter: Duration = .seconds(600)

    static let maximumDelay: Duration = .seconds(30)

    /// True when a connection lasted long enough that the next failure should start from scratch.
    /// A connection that never reached `.online` never counts.
    static func countsAsStable(onlineFor: Duration?) -> Bool {
        guard let onlineFor else { return false }
        return onlineFor >= stabilityWindow
    }

    static func hasGivenUp(retryingFor: Duration) -> Bool { retryingFor >= giveUpAfter }

    /// Doubles per attempt up to the ceiling. `attempt` is 1 for the first retry.
    static func delay(forAttempt attempt: Int) -> Duration {
        guard attempt > 1 else { return .seconds(1) }
        // The exponent is clamped before the Duration is built, not after. `Duration` holds
        // attoseconds in 128 bits, so 2^(a few dozen) seconds traps on overflow rather than
        // producing a large value for `min` to discard.
        let exponent = min(attempt - 1, 16)
        return min(maximumDelay, .seconds(pow(2.0, Double(exponent))))
    }
}

/// Whether the app can open straight onto a Mac instead of asking which one.
enum MachineAutoSelection: Equatable {
    /// At least one reachability probe has not answered yet. Ask again when it does.
    case waiting
    /// Every probe has answered and the machine list is what should be shown.
    case showTheList
    case select(SavedConnectionID)

    /// A sole pairing needs no choice. With several pairings, keep the existing shortcut for a
    /// starred Mac when it is the only one reachable.
    static func choice(hosts: [SavedHostDescriptor],
                       statuses: [SavedConnectionID: ConnectionPhase],
                       isStarred: (SavedConnectionID) -> Bool) -> MachineAutoSelection {
        if hosts.count == 1, let host = hosts.first { return .select(host.connectionID) }
        // Mid-refresh one host can be online while the rest are still connecting, which reads as
        // "the only one reachable" and is not the same thing.
        for host in hosts {
            guard let phase = statuses[host.connectionID] else { return .waiting }
            if phase.isSettling { return .waiting }
        }
        let reachable = hosts.filter { statuses[$0.connectionID] == .online }
        guard reachable.count == 1, let host = reachable.first,
              isStarred(host.connectionID) else { return .showTheList }
        return .select(host.connectionID)
    }
}

/// The workspace to show for a Mac: repairing a selection the Mac has closed, and, where the
/// layout can afford it, filling an empty detail column.
enum WorkspaceAutoSelection {
    /// Keeps the current choice while it still exists, otherwise the one this device was last left
    /// on, otherwise the first — the same order `PaneSelectionStore` resolves a pane in.
    ///
    /// `opensWithoutAsking` is false where choosing a workspace means being taken into its
    /// terminal, which is the whole screen on a narrow layout: landing there on launch leaves no
    /// sign of which Mac or workspace is in front of you. Repairing a stale selection still
    /// happens either way, because being held in a workspace the Mac has closed is worse than
    /// being moved.
    static func choice(workspaces: [RemoteWorkspaceItem], current: UUID?, remembered: UUID?,
                       opensWithoutAsking: Bool) -> UUID? {
        guard !workspaces.isEmpty else { return nil }
        if let current, workspaces.contains(where: { $0.id.rawValue == current }) { return current }
        guard current != nil || opensWithoutAsking else { return nil }
        let match = workspaces.first { $0.id.rawValue == remembered }
        return (match ?? workspaces[0]).id.rawValue
    }
}

struct TerminalSurfaceID: Hashable, Sendable {
    let connection: SavedConnectionID
    let sessionID: UUID
}

struct TerminalRoute: Hashable, Identifiable, Sendable {
    let connectionID: SavedConnectionID
    let workspaceID: UUID
    let groupID: UUID
    let tabID: UUID
    let sessionID: UUID
    let title: String
    var hostID: UUID { connectionID.hostID }
    var id: TerminalSurfaceID { TerminalSurfaceID(connection: connectionID, sessionID: sessionID) }
}

struct BrowserRoute: Hashable, Identifiable, Sendable {
    let connectionID: SavedConnectionID
    let workspaceID: UUID
    let groupID: UUID
    let tabID: UUID
    let title: String
    let url: URL?
    var hostID: UUID { connectionID.hostID }
    var id: String { "\(connectionID.relayOrigin)|\(connectionID.accountID)|\(connectionID.hostID)|\(tabID)" }
}

enum CompanionRoute: Hashable {
    case terminal(TerminalRoute)
    case browser(BrowserRoute)
    case conversation(ConversationRoute)

    var tabID: UUID? {
        switch self {
        case .terminal(let route): route.tabID
        case .browser(let route): route.tabID
        case .conversation(let route): route.tabID
        }
    }
}

enum CompanionSheet: Identifiable {
    case settings
    case addHost
    case hostActions(SavedConnectionID)
    case workspaceActions(UUID)
    case folderActions(UUID)
    case terminalActions(TerminalRoute)
    case terminalComposer(TerminalRoute)
    case terminalImageUpload(TerminalRoute)

    var id: String {
        switch self {
        case .settings: "settings"
        case .addHost: "add-host"
        case .hostActions(let id): "host-\(id.relayOrigin)-\(id.accountID)-\(id.hostID)"
        case .workspaceActions(let id): "workspace-\(id)"
        case .folderActions(let id): "folder-\(id)"
        case .terminalActions(let route): "terminal-\(route.id)"
        case .terminalComposer(let route): "composer-\(route.id)"
        case .terminalImageUpload(let route): "image-\(route.id)"
        }
    }
}

struct CloseConfirmationPrompt: Identifiable {
    let id = UUID()
    let processNames: [String]
    let token: String
}

struct NotificationDestination: Sendable {
    let connectionID: SavedConnectionID
    let workspaceID: UUID?
    let tabID: UUID?
    let sessionID: UUID?
}

@MainActor
final class NotificationRouteBroker {
    static let shared = NotificationRouteBroker()
    private var pending: [NotificationDestination] = []

    func publish(_ destination: NotificationDestination) {
        pending.append(destination)
    }

    func claim() -> NotificationDestination? {
        guard !pending.isEmpty else { return nil }
        return pending.removeFirst()
    }
}

actor WorkspaceVisibilityGate {
    private var isHeld = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var waitOrder: [UUID] = []

    /// Returns true when the caller now holds the permit and owes a `release()`. A caller cancelled
    /// while queued gets false instead, so it never releases a permit another task is holding.
    func acquire() async -> Bool {
        if !isHeld {
            isHeld = true
            return true
        }
        let ticket = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiters[ticket] = continuation
                waitOrder.append(ticket)
            }
        } onCancel: {
            Task { await self.abandon(ticket) }
        }
    }

    /// Hands the permit straight to the next waiter, or frees it when nobody is queued.
    func release() {
        while let next = waitOrder.first {
            waitOrder.removeFirst()
            if let continuation = waiters.removeValue(forKey: next) {
                continuation.resume(returning: true)
                return
            }
        }
        isHeld = false
    }

    private func abandon(_ ticket: UUID) {
        guard let continuation = waiters.removeValue(forKey: ticket) else { return }
        waitOrder.removeAll { $0 == ticket }
        continuation.resume(returning: false)
    }
}

@MainActor
@Observable
final class SceneModel {
    /// Injectable so the reconnect rules can be driven in a test without waiting on real seconds,
    /// matching the `now` seam `CompanionHostModel` already takes.
    @ObservationIgnored let now: () -> ContinuousClock.Instant

    init(now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now },
         paneSelections: PaneSelectionStore = PaneSelectionStore()) {
        self.now = now
        self.paneSelections = paneSelections
    }

    // MARK: What this device last looked at

    @ObservationIgnored private let paneSelections: PaneSelectionStore
    /// Bumped on every write, so views read the store as observable state instead of keeping a copy.
    private(set) var paneSelectionRevision = 0
    /// Tabs made from this device that the Mac has not listed yet. Until it does, what is on screen
    /// is a stand-in and must not replace the remembered choice.
    var tabsAwaitingProjection: Set<TabID> = []
    /// The tab the workspace view is showing, when no route is pushed over it.
    var shownWorkspaceTab: UUID?
    /// A tab the workspace view should move to; a wide layout keeps its own per-pane choice.
    var requestedTab: PaneSelection?
    /// A tab to push once the Mac lists it, for a layout that only shows what is pushed.
    var openWhenListed: TabID?
    /// What the last list said about new conversations.
    @ObservationIgnored var lastConversationOffer: Bool?

    var onScreenTab: UUID? {
        guard let last = path.last else { return shownWorkspaceTab }
        return last.tabID
    }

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
        let remembered = paneSelections.selection(for: workspaceID)
        if let awaited = remembered?.tabID, tabsAwaitingProjection.contains(awaited) { return }
        // A conversation left out of the list is hidden, not closed.
        if projection?.conversationsOmitted == true, let hidden = remembered?.tabID,
           projection?.workspaces.contains(where: { $0.groups.contains { $0.tabs.contains { $0.id == hidden } } })
            == false { return }
        guard remembered != selection else { return }
        selectPane(selection, for: workspaceID)
    }

    // MARK: A paired Mac's conversations

    var macConversations: CompanionConversationServer?
    @ObservationIgnored var macTransport: HostConversationTransport?
    @ObservationIgnored var pendingBinds: [String: PendingConversationBind] = [:]
    @ObservationIgnored var bindTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored var bindRetrySleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// Stands in for the connection's commands in fixtures and tests.
    @ObservationIgnored var commandOverride: (
        @MainActor (CommandOperation, MessageMetadata, Data) async throws -> Data?)?

    var path: [CompanionRoute] = [] {
        didSet {
            guard let destination = path.last else { return }
            // Whatever is opened meanwhile is where the person went.
            openWhenListed = nil
            let connection: SavedConnectionID
            let tabID: TabID
            let workspaceID: UUID
            let groupID: UUID
            switch destination {
            case .terminal(let route):
                connection = route.connectionID; tabID = TabID(rawValue: route.tabID)
                workspaceID = route.workspaceID; groupID = route.groupID
            case .browser(let route):
                connection = route.connectionID; tabID = TabID(rawValue: route.tabID)
                workspaceID = route.workspaceID; groupID = route.groupID
            case .conversation(let route):
                // A server's conversations are not tabs of any workspace.
                guard let tab = route.tabID, let workspace = route.workspaceID, let group = route.groupID,
                      let selected = selectedConnectionID else { return }
                connection = selected; tabID = TabID(rawValue: tab)
                workspaceID = workspace; groupID = group
            }
            // Opening from the inbox or a notification pushes a route past the workspace view, so
            // the choice is saved here as well. It was asked for, so it outranks a tab still to arrive.
            if projection?.workspaces.contains(where: { $0.id.rawValue == workspaceID }) == true {
                let selection = PaneSelection(groupID: TabGroupID(rawValue: groupID), tabID: tabID)
                let workspace = WorkspaceID(rawValue: workspaceID)
                if paneSelections.selection(for: workspace) != selection { selectPane(selection, for: workspace) }
            }
            var recent = recentSessionDestinations[connection] ?? []
            recent.removeAll { $0 == tabID }
            recent.insert(tabID, at: 0)
            recentSessionDestinations[connection] = Array(recent.prefix(32))
        }
    }
    var conversationServer: CompanionConversationServer?
    /// Servers that had a conversation waiting for a person when they were last connected.
    private(set) var serversWaitingForPerson: Set<String> = []
    @ObservationIgnored private let conversationSupport = RelayConversationSupport()
    @ObservationIgnored let conversationDrafts = ConversationDrafts()
    private var recentSessionDestinations: [SavedConnectionID: [TabID]] = [:]
    var recentSessionTabIDs: [TabID] {
        guard let connection = selectedConnectionID else { return [] }
        return recentSessionDestinations[connection] ?? []
    }
    /// Inbox rows the user read or swiped away, with the tab's activity and activity date then.
    /// The host keeps an unanswered question as it is after a read, so the phone remembers the
    /// read itself. A mark ends when the agent does something new: a newer date, or a move to
    /// working or to a different attention state. A move to a quiet state does not end it,
    /// because a read itself turns a finished tab ready. The state check covers `.working`,
    /// which does not move the date, and older hosts, which send no date.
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
    private var readInboxRows: [SavedConnectionID: [TabID: InboxMark]] = [:]
    private var dismissedInboxRows: [SavedConnectionID: [TabID: InboxMark]] = [:]
    func markInboxRowRead(_ tab: RemoteTabProjection) {
        guard let connection = selectedConnectionID else { return }
        readInboxRows[connection, default: [:]][tab.id] = InboxMark(tab)
    }
    /// Undoes a read the host did not accept, so the dot matches what the host will send later.
    func clearInboxRowRead(_ tab: RemoteTabProjection, connection: SavedConnectionID) {
        guard let mark = readInboxRows[connection]?[tab.id], mark.applies(to: tab) else { return }
        readInboxRows[connection]?[tab.id] = nil
    }
    func dismissInboxRow(_ tab: RemoteTabProjection) {
        guard let connection = selectedConnectionID else { return }
        dismissedInboxRows[connection, default: [:]][tab.id] = InboxMark(tab)
    }
    /// A mark that stopped applying once must not apply again when the tab goes back to the
    /// same state, so ended marks are dropped as each projection arrives.
    func pruneInboxMarks(in projection: RemoteWorkspaceProjection, connection: SavedConnectionID) {
        let tabs = Dictionary(projection.workspaces.flatMap { $0.groups.flatMap(\.tabs) }.map { ($0.id, $0) },
                              uniquingKeysWith: { first, _ in first })
        func keep(_ marks: [TabID: InboxMark]?) -> [TabID: InboxMark]? {
            marks?.filter { id, mark in tabs[id].map(mark.applies) ?? false }
        }
        readInboxRows[connection] = keep(readInboxRows[connection])
        dismissedInboxRows[connection] = keep(dismissedInboxRows[connection])
    }
    func isInboxRowRead(_ tab: RemoteTabProjection) -> Bool {
        guard let connection = selectedConnectionID else { return false }
        return readInboxRows[connection]?[tab.id]?.applies(to: tab) == true
    }
    func isInboxRowDismissed(_ tab: RemoteTabProjection) -> Bool {
        guard let connection = selectedConnectionID else { return false }
        return dismissedInboxRows[connection]?[tab.id]?.applies(to: tab) == true
    }
    var sheet: CompanionSheet?
    var selectedConnectionID: SavedConnectionID? {
        didSet {
            guard oldValue != selectedConnectionID else { return }
            // SwiftUI starts the replacement connection after observing this change. Fence the
            // previous server's events now so they can't repopulate the next server's workspace list.
            connectionGeneration = UUID()
            eventTask?.cancel()
            reconnectTask?.cancel()
            if let selectedConnectionID {
                prepareNavigation(replacing: oldValue, with: selectedConnectionID)
            }
        }
    }
    var selectedHostID: UUID? { selectedConnectionID?.hostID }
    var selectedWorkspaceID: UUID? {
        didSet { if selectedWorkspaceID != oldValue { openWhenListed = nil } }
    }
    var secondaryTerminal: TerminalRoute?
    var connectionPhase: ConnectionPhase = .disconnected {
        didSet {
            guard connectionPhase != oldValue else { return }
            if connectionPhase.provesRelayAnswered {
                DeviceNetworkMonitor.shared.relayAnswered()
            } else if connectionPhase.hasFailed {
                DeviceNetworkMonitor.shared.connectionWentDown()
            }
        }
    }
    var connectionID: UUID?
    /// Relay readiness precedes the Mac handshake; terminal messages need the authenticated channel.
    var terminalAttachmentConnectionID: UUID? {
        connectionPhase == .online ? connectionID : nil
    }
    var projection: RemoteWorkspaceProjection? {
        didSet {
            if let projection, let connection = selectedConnectionID {
                pruneInboxMarks(in: projection, connection: connection)
            }
        }
    }
    /// Process-wide, not per scene: the one-live-view-per-profile rule only means anything if every
    /// browser view in the app consults the same cache, and the companion supports multiple scenes.
    @ObservationIgnored var browserProfileStores: BrowserProfileStores { .shared }
    @ObservationIgnored private var attachRetries: [TerminalSurfaceID: Int] = [:]
    @ObservationIgnored private var restoreDeadlines: [TerminalSurfaceID: Task<Void, Never>] = [:]
    /// Whether `projection` came from the connection that is live now. A list retained across a
    /// reconnect is good enough to read and to tap, but not good enough to decide that something
    /// a notification names does not exist: a workspace opened on the Mac since that list was
    /// sent is simply missing from it.
    private(set) var hasFreshProjection = false
    var errorMessage: String?
    var terminalStates: [TerminalSurfaceID: TerminalSurfaceState] = [:]

    func terminalPreviewState(for route: TerminalRoute) -> TerminalSurfaceState? {
        terminalStates[route.id] ?? recentTerminalStates[route.id]
    }

    func composerDraft(for route: TerminalRoute) -> TerminalComposerDraft {
        TerminalDraftStore.shared.draft(for: route)
    }

    private struct SelectedNativeTerminal: Sendable {
        let route: TerminalRoute
        let serverEndpointID: String
        let discoverTransport: @MainActor @Sendable () async throws -> CloudflareRelayTerminal
        var attempt = UUID()
        var task: Task<Void, Never>?
        var connectionTask: Task<Bool, Error>?
        var didTimeOut = false
        var owner: NativeRelayTerminalOwner?
        var continuity = NativeTerminalContinuity()
    }

    @ObservationIgnored private var nativeTerminal: SelectedNativeTerminal?
    private var connection: CompanionHostConnection?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    private var connectionGeneration = UUID()
    private var visibleSessionOrder: [TerminalSurfaceID] = []
    private var workspaceVisibleSessions: Set<TerminalSurfaceID> = []
    private var workspaceVisibilityOwnerID: UUID?
    private var workspaceVisibilityGeneration = UUID()
    private let workspaceVisibilityGate = WorkspaceVisibilityGate()
    private var pendingNotification: NotificationDestination?
    private var activeHost: SavedHostDescriptor?
    private weak var services: CompanionServices?
    private var recentTerminalStates: [TerminalSurfaceID: TerminalSurfaceState] = [:]
    private var recentTerminalOrder: [TerminalSurfaceID] = []

    private func restoredTerminalState(for route: TerminalRoute) -> TerminalSurfaceState {
        recentTerminalOrder.removeAll { $0 == route.id }
        let state = recentTerminalStates.removeValue(forKey: route.id) ?? TerminalSurfaceState(route: route)
        state.route = route
        return state
    }

    /// Records one step of attaching or detaching a terminal, with the scene state that decides
    /// whether the pane can leave its "Attaching terminal" placeholder. The pane shows that
    /// placeholder for exactly as long as `terminalStates` has no entry for its session.
    func traceAttach(_ message: String, session: UUID?, _ extra: String = "") {
        let presented: String = if case .terminal(let visible) = path.last {
            DiagnosticsLog.short(visible.sessionID)
        } else {
            "none"
        }
        let hasState = session.map { id in terminalStates.keys.contains { $0.sessionID == id } } ?? false
        var detail = "session=\(DiagnosticsLog.short(session)) state=\(hasState) presented=\(presented)"
            + " legacy=\(visibleSessionOrder.count) workspace=\(workspaceVisibleSessions.count)"
            + " phase=\(connectionPhase.traceName) conn=\(DiagnosticsLog.short(connectionID))"
        if !extra.isEmpty { detail += " \(extra)" }
        Task { await DiagnosticsLog.shared.record(category: "attach", message, detail: detail) }
    }

    /// A `RemoteError` case names the failure without any text from elsewhere. Other errors log
    /// only their type, because their descriptions can carry paths or host text.
    static func traceName(_ error: Error) -> String {
        if let remote = error as? RemoteError { return "RemoteError.\(remote)" }
        return String(describing: type(of: error))
    }

    func cacheTerminalSurface(_ id: TerminalSurfaceID) {
        if terminalStates[id] != nil { traceAttach("surface removed", session: id.sessionID) }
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

    private var isSceneActive = true
    private var reconnectAttempt = 0
    /// When the current connection reached `.online`, used to tell a connection that worked from
    /// one that merely got as far as saying hello.
    @ObservationIgnored private var onlineSince: ContinuousClock.Instant?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?

    /// When the run of failed reconnects began, so giving up is decided on elapsed time rather
    /// than a count that a brief success can reset.
    @ObservationIgnored private var retryingSince: ContinuousClock.Instant?
    private struct LeaseRenewal: Sendable {
        let id: UUID
        let task: Task<Void, Never>
    }
    @ObservationIgnored private var leaseRenewals: [TerminalSurfaceID: LeaseRenewal] = [:]

    // Cancellation uses Sendable task handles and needs no executor hop. Keeping teardown
    // nonisolated avoids the older iOS runtime's task-local cleanup crash outside a Swift task.
    nonisolated deinit {
        nativeTerminal?.task?.cancel()
        eventTask?.cancel()
        reconnectTask?.cancel()
        for renewal in leaseRenewals.values { renewal.task.cancel() }
        for bind in bindTasks.values { bind.cancel() }
    }

    func connect(to host: SavedHostDescriptor, services: CompanionServices,
                 resetBackoff: Bool = true) async {
        guard selectedConnectionID == nil || selectedConnectionID == host.connectionID else { return }
        // A retry from the previous route can have left its sleep just before
        // the user made an explicit native selection.
        if !resetBackoff, nativeTerminal != nil { return }
        await stopNativeTerminal()
        // A paired Mac and a MyTerm server cannot both hold this device's relay connection.
        await closeConversations()
        guard nativeTerminal == nil,
              selectedConnectionID == nil || selectedConnectionID == host.connectionID else { return }
        if resetBackoff {
            reconnectAttempt = 0
            retryingSince = nil
        }
        onlineSince = nil
        prepareNavigation(replacing: activeHost?.connectionID, with: host.connectionID)
        activeHost = host
        self.services = services
        let generation = UUID()
        connectionGeneration = generation
        eventTask?.cancel()
        eventTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAllLeaseRenewals()
        let previousConnection = connection
        connection = nil
        connectionPhase = .connecting
        await suspendMacConversationLink()
        Task { await DiagnosticsLog.shared.record(category: "connection", "connecting",
                                                  detail: "host=\(DiagnosticsLog.short(host.hostID))") }
        // The last known workspaces stay on screen while this host is reconnected. Clearing them
        // tore the whole workspace view out of the hierarchy on every attempt, so a session that
        // kept dropping left nothing to read and nothing to tap: on a phone the list came back by
        // going back, but on an iPad both columns emptied and there was no way to move to a
        // workspace that still worked. A command sent against this list while there is no
        // connection fails on its own, and `prepareNavigation` has already dropped the list when
        // the host itself changed.
        connectionID = nil
        hasFreshProjection = false
        disableAllInput()
        traceAttach("connecting: clearing all surfaces", session: nil)
        for id in Array(terminalStates.keys) { cacheTerminalSurface(id) }
        terminalStates.removeAll()
        visibleSessionOrder.removeAll()
        workspaceVisibleSessions.removeAll()
        workspaceVisibilityOwnerID = nil
        workspaceVisibilityGeneration = UUID()
        if let previousConnection { await previousConnection.disconnect() }
        guard connectionGeneration == generation else { return }
        do {
            let connection = try await services.connection(for: host)
            guard connectionGeneration == generation else { return }
            self.connection = connection
            await connection.setConversationHandler { [weak self] parameters in
                await self?.receiveConversationTunnel(parameters, generation: generation)
            }
            let events = try await connection.connect()
            guard connectionGeneration == generation else {
                await connection.disconnect()
                return
            }
            eventTask = Task { [weak self] in
                do {
                    for try await event in events {
                        guard let self else { return }
                        await self.consume(event, generation: generation)
                    }
                    if self?.connectionGeneration == generation {
                        self?.handleConnectionFailure(RemoteError.disconnected,
                                                      generation: generation)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if self?.connectionGeneration == generation {
                        self?.handleConnectionFailure(error, generation: generation)
                    }
                }
            }
        } catch {
            guard connectionGeneration == generation else { return }
            handleConnectionFailure(error, generation: generation)
        }
    }

    func disconnect() async {
        activeHost = nil
        clearSelectionAndNavigation()
        await stopConnection()
        await closeConversations()
        await closeMacConversations()
    }

    func disconnect(ifConnectedTo connectionID: SavedConnectionID) async {
        guard (selectedConnectionID ?? activeHost?.connectionID) == connectionID else { return }
        await disconnect()
    }

    func prepareNavigation(replacing previous: SavedConnectionID?,
                           with next: SavedConnectionID) {
        guard let previous, previous != next else { return }
        dropMacConversations()
        path.removeAll()
        selectedWorkspaceID = nil
        secondaryTerminal = nil
        // Another Mac's workspaces are not a stale view of this one's, they are the wrong list, and
        // a tap on one would name a workspace the new host has never heard of.
        projection = nil
        hasFreshProjection = false
    }

    func clearSelectionAndNavigation() {
        dropMacConversations()
        selectedConnectionID = nil
        selectedWorkspaceID = nil
        path.removeAll()
        secondaryTerminal = nil
        sheet = nil
        projection = nil
        terminalStates.removeAll()
        visibleSessionOrder.removeAll()
        workspaceVisibleSessions.removeAll()
        workspaceVisibilityOwnerID = nil
        workspaceVisibilityGeneration = UUID()
    }

    func navigateToWorkspace(_ workspaceID: UUID) {
        selectedWorkspaceID = workspaceID
        if let current = path.last {
            switch current {
            case .terminal(let route) where route.workspaceID == workspaceID:
                return
            case .browser(let route) where route.workspaceID == workspaceID:
                return
            case .conversation(let route) where route.workspaceID == workspaceID:
                return
            default:
                break
            }
        }
        path.removeAll()
    }

    /// How long the connection stays up after the app leaves the screen. A quick visit to another
    /// app comes back to a live terminal instead of a reattach. It is shorter than the background
    /// time iOS gives, so the teardown always runs before the app is suspended.
    static let backgroundGracePeriod: Duration = .seconds(20)
    /// Injectable so tests can end the grace period without waiting on real seconds.
    @ObservationIgnored var backgroundGraceSleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// Asks iOS to keep the app running while the grace period lasts. The closure it gets runs if
    /// iOS takes that time back early. The returned closure gives the time back.
    @ObservationIgnored var beginBackgroundTime: @MainActor (_ expired: @escaping @MainActor () -> Void)
        -> @MainActor () -> Void = UIKitBackgroundTime.begin
    @ObservationIgnored private var backgroundGrace: BackgroundGrace?
    private struct BackgroundGrace {
        let id = UUID()
        var timer: Task<Void, Never>?
        var endBackgroundTime: (@MainActor () -> Void)?
    }
    var isInBackgroundGrace: Bool { backgroundGrace != nil }

    /// The app left the screen. The connection stays up for `backgroundGracePeriod`, then closes
    /// as `setSceneActive(false)` always did. This device keeps control meanwhile: the Mac, or
    /// another device with Take control automatically, can take it over by typing.
    func sceneDidEnterBackground(services: CompanionServices) async {
        guard isSceneActive, backgroundGrace == nil else { return }
        var grace = BackgroundGrace()
        let id = grace.id
        grace.endBackgroundTime = beginBackgroundTime { [weak self] in
            Task { await self?.endBackgroundGrace(id, services: services) }
        }
        let sleep = backgroundGraceSleep
        grace.timer = Task { [weak self] in
            do { try await sleep(Self.backgroundGracePeriod) } catch { return }
            await self?.endBackgroundGrace(id, services: services)
        }
        backgroundGrace = grace
    }

    /// The app is on screen again. Inside the grace period the connection is still up, so there is
    /// nothing to reattach. `setSceneActive(true)` still runs, to reconnect if it failed meanwhile.
    func sceneDidBecomeActive(services: CompanionServices) async {
        if let grace = backgroundGrace {
            backgroundGrace = nil
            grace.timer?.cancel()
            grace.endBackgroundTime?()
        }
        await setSceneActive(true, services: services)
    }

    private func endBackgroundGrace(_ id: UUID, services: CompanionServices) async {
        guard let grace = backgroundGrace, grace.id == id else { return }
        backgroundGrace = nil
        grace.timer?.cancel()
        await setSceneActive(false, services: services)
        grace.endBackgroundTime?()
    }

    func setSceneActive(_ active: Bool, services: CompanionServices) async {
        // `.failed` counts as much as `.disconnected`. It did not, so a connection that had run out
        // of retries sat there for good: coming back to the app changed neither flag, the guard
        // returned, and nothing called `connect` again. Coming back is also what cancels a pending
        // backoff sleep, instead of making the user wait out a delay they cannot see.
        let needsConnection = connectionPhase == .disconnected || connectionPhase.hasFailed
        guard isSceneActive != active || (active && needsConnection) else { return }
        isSceneActive = active
        if active {
            await conversationServer?.resume()
            await macConversations?.resume()
        }
        if let selected = nativeTerminal, selected.route.connectionID == selectedConnectionID {
            await withWorkspaceVisibilityLock {
                guard isSceneActive == active, nativeTerminal?.route.id == selected.route.id else { return }
                if active {
                    await attachNativeRelay(selected.route, refreshing: false)
                } else {
                    await cancelNativeRelayAttachment(selected.route)
                }
            }
            if !isSceneActive { await conversationServer?.suspend() }
            return
        }
        if !active {
            await conversationServer?.suspend()
            await macConversations?.suspend()
            await stopConnection()
        } else if let connectionID = selectedConnectionID,
                  let host = services.savedHosts.first(where: { $0.connectionID == connectionID }) {
            await connect(to: host, services: services)
        }
    }

    private func stopConnection() async {
        await stopNativeTerminal()
        connectionGeneration = UUID()
        eventTask?.cancel()
        eventTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        cancelAllLeaseRenewals()
        let previousConnection = connection
        connection = nil
        connectionPhase = .disconnected
        connectionID = nil
        onlineSince = nil
        disableAllInput()
        await suspendMacConversationLink()
        if let previousConnection { await previousConnection.disconnect() }
    }

    func openBrowserProxy(_ route: BrowserRoute, owner: UUID) async throws -> RemoteBrowserProxyEndpoint {
        guard route.connectionID == selectedConnectionID, connectionPhase == .online,
              let connection else { throw RemoteError.disconnected }
        return try await connection.openBrowserProxy(route, owner: owner)
    }

    func closeBrowserProxy(_ route: BrowserRoute, owner: UUID) async {
        await connection?.closeBrowserProxy(route, owner: owner)
    }

    /// The Mac's own data-store identifier for this browser tab, read from the latest projection so
    /// the companion follows the workspace's "Browser data" scope as the Mac changes it. Nil against a
    /// Mac that predates cookie sharing.
    func browserProfileStoreID(_ route: BrowserRoute) -> UUID? {
        projection?.workspaces
            .first { $0.id.rawValue == route.workspaceID }?
            .groups.first { $0.id.rawValue == route.groupID }?
            .tabs.first { $0.id.rawValue == route.tabID }?
            .browserProfileStoreID
    }

    /// Pages the Mac's cookies for a profile. A missing capability or a workspace with sharing off
    /// comes back empty rather than as an error: the companion still has its own jar to browse with.
    /// A pull, and whether it reached the end of the Mac's jar.
    ///
    /// Completeness has to be reported, not assumed. A page that fails partway returns what arrived
    /// so far, and treating that as the whole jar makes every cookie that was not fetched look
    /// deleted on the Mac — which the reconciler would then delete locally. A truncated pull is
    /// still worth applying, because applying only ever adds; it just cannot be used to decide what
    /// is gone.
    struct BrowserCookiePull {
        var cookies: [RemoteBrowserCookie] = []
        var isComplete = false
    }

    func pullBrowserCookies(_ route: BrowserRoute, profileStoreID: UUID) async -> BrowserCookiePull {
        var pull = BrowserCookiePull()
        var cursor: String?

        for _ in 0..<RemoteBrowserCookieTransfer.maximumPullPages {
            let request: RemoteBrowserCookiePullRequest
            do { request = try RemoteBrowserCookiePullRequest(profileStoreID: profileStoreID, cursor: cursor) }
            catch { return pull }

            guard let payload = try? JSONEncoder().encode(request) else { return pull }
            let result: Data?
            do { result = try await command(.browserCookiePull, metadata: metadata(route: route), payload: payload) }
            catch { return pull }

            guard let result,
                  let response = try? JSONDecoder().decode(RemoteBrowserCookiePullResponse.self, from: result)
            else { return pull }

            pull.cookies.append(contentsOf: response.cookies)
            guard let next = response.nextCursor else {
                pull.isComplete = true
                return pull
            }
            cursor = next
        }
        // Ran out of pages with a cursor still outstanding, so the jar is bigger than the ceiling.
        return pull
    }

    /// Sends the companion's cookies back a chunk at a time, awaiting each one so a slow link cannot
    /// pile up in-flight commands. Returns how many the Mac stored.
    ///
    /// Deletions ride the first chunk. They are keys rather than cookies, so they are small, and
    /// sending them once avoids re-deleting on every chunk.
    @discardableResult
    func pushBrowserCookies(
        _ route: BrowserRoute,
        profileStoreID: UUID,
        cookies: [RemoteBrowserCookie],
        removed: [RemoteBrowserCookieKey] = []
    ) async -> Int {
        var pages = RemoteBrowserCookieTransfer.pages(of: cookies)
        let removedPages = RemoteBrowserCookieTransfer.keyPages(of: removed)
        // Pad with cookie-less chunks so every page of deletions has one to ride in, which also
        // covers a push that only deletes.
        while pages.count < removedPages.count { pages.append([]) }
        guard !pages.isEmpty, pages.count <= RemoteBrowserCookieTransfer.maximumChunkCount else { return 0 }
        let transferID = UUID()
        var accepted = 0

        for (index, page) in pages.enumerated() {
            let request: RemoteBrowserCookiePushRequest
            do {
                request = try RemoteBrowserCookiePushRequest(
                    profileStoreID: profileStoreID, transferID: transferID,
                    chunkIndex: index, chunkCount: pages.count, cookies: page,
                    removed: index < removedPages.count ? removedPages[index] : []
                )
            } catch { return accepted }

            guard let payload = try? JSONEncoder().encode(request) else { return accepted }
            let result: Data?
            do { result = try await command(.browserCookiePush, metadata: metadata(route: route), payload: payload) }
            catch { return accepted }

            guard let result,
                  let response = try? JSONDecoder().decode(RemoteBrowserCookiePushResponse.self, from: result)
            else { return accepted }
            accepted += response.acceptedCount
        }
        return accepted
    }

    private func metadata(route: BrowserRoute) -> MessageMetadata {
        MessageMetadata(hostID: route.hostID, workspaceID: route.workspaceID,
                        groupID: route.groupID, tabID: route.tabID)
    }

    // MARK: Conversations

    func showConversation(_ route: ConversationRoute) {
        path = [.conversation(route)]
    }

    /// Makes `serverID` the selected conversation server and checks what it supports. Nothing else
    /// may hold the relay connection meanwhile, unless this server already owns it.
    func prepareConversations(
        serverID: String, name: String,
        discoverTransport: @escaping @MainActor @Sendable () async throws -> CloudflareRelayTerminal
    ) async {
        // A server and a paired Mac cannot both hold this device's relay connection.
        await closeMacConversations()
        if conversationServer?.serverID != serverID {
            await closeConversations()
            guard !Task.isCancelled, conversationServer == nil else { return }
            let server = CompanionConversationServer(serverID: serverID, name: name, drafts: conversationDrafts)
            conversationServer = server
            if !isSceneActive { await server.suspend() }
        }
        await conversationServer?.prepare(support: conversationSupport) { use in
            try await discoverTransport().serverOpener(use)
        }
    }

    func closeConversations() async {
        guard let server = conversationServer else { return }
        if server.isWaitingForPerson {
            serversWaitingForPerson.insert(server.serverID)
        } else if server.availability == .available {
            serversWaitingForPerson.remove(server.serverID)
        }
        conversationServer = nil
        path.removeAll {
            if case .conversation(let route) = $0 { route.serverID == server.serverID } else { false }
        }
        await server.close()
    }

    /// The server's terminal: on the shared stream when conversations are on it, otherwise on a
    /// connection of its own.
    func withNativeOwner<Output: Sendable>(
        _ transport: CloudflareRelayTerminal, serverEndpointID: String,
        _ use: @escaping @Sendable (NativeRelayTerminalOwner) async throws -> Output
    ) async throws -> Output {
        guard conversationServer?.serverID == serverEndpointID, let link = conversationServer?.link else {
            return try await transport.withOwner(use)
        }
        return try await link.withTerminal(clientID: transport.terminalClientID(), use)
    }

    func selectNativeRelay(
        _ route: TerminalRoute, serverEndpointID: String,
        discoverTransport: @escaping @MainActor @Sendable () async throws -> CloudflareRelayTerminal
    ) async throws {
        guard try CloudflareCompanionTransport.connectionID(for: serverEndpointID) == route.hostID else {
            throw RemoteError.wrongPeer
        }
        selectedConnectionID = route.connectionID
        await stopConnection()
        try Task.checkCancellation()
        guard selectedConnectionID == route.connectionID else { throw CancellationError() }
        activeHost = nil
        // An explicit choice starts a new continuity baseline. Retry preserves the current one.
        terminalStates.removeValue(forKey: route.id)
        recentTerminalStates.removeValue(forKey: route.id)
        nativeTerminal = SelectedNativeTerminal(route: route, serverEndpointID: serverEndpointID,
                                                discoverTransport: discoverTransport)
        path = [.terminal(route)]
        await attachNativeRelay(route, refreshing: false)
    }

    private func stopNativeTerminal() async {
        let previous = nativeTerminal
        nativeTerminal = nil
        if let previous { cancelRestoreDeadline(for: previous.route.id) }
        previous?.task?.cancel()
        await previous?.task?.value
    }

    private func attachNativeRelay(_ route: TerminalRoute, refreshing: Bool) async {
        guard isSceneActive, selectedConnectionID == route.connectionID,
              let selected = nativeTerminal, selected.route.id == route.id else { return }
        if selected.task != nil {
            guard refreshing else { return }
            // Invalidate old callbacks before cancellation wakes their socket and reader.
            let retiredAttempt = UUID()
            nativeTerminal?.attempt = retiredAttempt
            nativeTerminal?.owner = nil
            selected.task?.cancel()
            await selected.task?.value
            guard isSceneActive, nativeTerminal?.attempt == retiredAttempt else { return }
        }
        let state = terminalStates[route.id] ?? restoredTerminalState(for: route)
        state.prepareForReattachment()
        state.usesNativeRelay = true
        terminalStates[route.id] = state
        connectionPhase = .connecting
        let attempt = UUID()
        nativeTerminal?.attempt = attempt
        armRestoreDeadline(for: route, nativeAttempt: attempt)
        nativeTerminal?.task = Task { [weak self] in
            var retries = 0
            var retryingSince: ContinuousClock.Instant?
            while !Task.isCancelled {
                let operation = Task { [weak self] in
                    let transport = try await selected.discoverTransport()
                    try Task.checkCancellation()
                    guard transport.matches(origin: route.connectionID.relayOrigin, accountID: route.connectionID.accountID,
                                            serverEndpointID: selected.serverEndpointID) else { throw RemoteError.wrongPeer }
                    guard let self else { throw CancellationError() }
                    return try await self.withNativeOwner(
                        transport, serverEndpointID: selected.serverEndpointID
                    ) { [weak self] owner in
                        do {
                            let live = try await owner.sessions()
                            guard live.contains(route.sessionID) else { throw RemoteError.sessionUnavailable }
                            let attached = try await owner.attach(sessionID: route.sessionID)
                            try await self?.publishNativeAttachment(attached, owner: owner, route: route, attempt: attempt)
                            while !Task.isCancelled {
                                let event = try await owner.nextEvent()
                                guard let self else { throw CancellationError() }
                                try await self.applyNativeEvent(event, owner: owner, route: route, attempt: attempt)
                            }
                            throw CancellationError()
                        } catch RemoteError.terminalOutputBehind {
                            guard try await self?.suspendNativeAttachment(route, attempt: attempt) == true else {
                                throw RemoteError.terminalOutputBehind
                            }
                            return true
                        }
                    }
                }
                self?.nativeTerminal?.didTimeOut = false
                self?.nativeTerminal?.connectionTask = operation
                do {
                    let retry = try await withTaskCancellationHandler { try await operation.value } onCancel: {
                        operation.cancel()
                    }
                    if !retry { return }
                } catch {
                    guard let self, !Task.isCancelled, self.nativeTerminal?.attempt == attempt else { return }
                    let timedOut = self.nativeTerminal?.didTimeOut == true
                    // A shared connection outlives the attempt, so a stalled one is replaced here.
                    if timedOut { await self.conversationServer?.link?.reset() }
                    guard !Task.isCancelled, self.nativeTerminal?.attempt == attempt else { return }
                    let failure = timedOut ? RemoteError.timedOut : error
                    let interruptedAt = self.now()
                    if ReconnectBackoff.countsAsStable(onlineFor: self.onlineSince.map({ interruptedAt - $0 })) {
                        retries = 0
                        retryingSince = nil
                    }
                    retryingSince = retryingSince ?? interruptedAt
                    let elapsed = retryingSince.map { interruptedAt - $0 } ?? .zero
                    guard CloudflareRelayTerminal.isRecoverableTransportFailure(failure),
                          !ReconnectBackoff.hasGivenUp(retryingFor: elapsed) else {
                        self.nativeRelayEnded(failure, route: route, attempt: attempt)
                        return
                    }
                    self.pauseNativeConnection(route)
                    retries += 1
                    self.traceAttach("native relay reconnecting", session: route.sessionID, "attempt=\(retries)")
                    do { try await Task.sleep(for: ReconnectBackoff.delay(forAttempt: retries)) }
                    catch { return }
                    guard !Task.isCancelled, self.nativeTerminal?.attempt == attempt else { return }
                    self.armRestoreDeadline(for: route, nativeAttempt: attempt)
                }
            }
        }
    }

    private func pauseNativeConnection(_ route: TerminalRoute) {
        nativeTerminal?.owner = nil
        nativeTerminal?.connectionTask = nil
        cancelRestoreDeadline(for: route.id)
        terminalStates[route.id]?.nativeConnectionInterrupted()
        onlineSince = nil
        connectionID = nil
        connectionPhase = .connecting
    }

    private func suspendNativeAttachment(_ route: TerminalRoute, attempt: UUID) throws -> Bool {
        guard nativeTerminal?.attempt == attempt, let state = terminalStates[route.id] else {
            throw CancellationError()
        }
        nativeTerminal?.owner = nil
        let retry = state.suspendNativeForCheckpoint()
        connectionID = nil
        connectionPhase = .connecting
        traceAttach("native output fell behind", session: route.sessionID, "willRetry=\(retry)")
        if retry { armRestoreDeadline(for: route, nativeAttempt: attempt) }
        return retry
    }

    private func publishNativeAttachment(_ attachment: NativeRelayTerminalOwner.Attachment,
                                          owner: NativeRelayTerminalOwner,
                                          route: TerminalRoute, attempt: UUID) throws {
        guard let selected = nativeTerminal, selected.attempt == attempt,
              let state = terminalStates[route.id] else { throw CancellationError() }
        guard let checkpoint = attachment.checkpoint, let sequence = attachment.checkpointSequence else {
            throw RemoteError.invalidMessage
        }
        try nativeTerminal?.continuity.accept(shellPID: attachment.shellPID, checkpointSequence: sequence,
                                              displayedSequence: state.sequence)
        nativeTerminal?.owner = owner
        state.presentNativeCheckpoint(checkpoint, sequence: sequence, generation: attempt)
        state.applyNativeControl(attachment.controller, ownClient: owner.clientID)
    }

    private func applyNativeEvent(_ event: NativeRelayTerminalOwner.Event, owner: NativeRelayTerminalOwner,
                                  route: TerminalRoute, attempt: UUID) throws {
        guard nativeTerminal?.attempt == attempt, let state = terminalStates[route.id]
        else { throw CancellationError() }
        switch event {
        case .output(let bytes): try state.appendNativeOutput(bytes)
        case .geometry(let columns, let rows):
            try state.appendNativeGeometry(columns: Int(columns), rows: Int(rows))
        case .control(let controller, let rejected):
            state.applyNativeControl(controller, ownClient: owner.clientID, rejected: rejected)
            if rejected { errorMessage = RemoteError.controlDenied.localizedDescription }
            sendAcceptedInput(route)
        }
    }

    func nativeRelayCheckpointImported(_ route: TerminalRoute, revision: Int) async {
        guard let selected = nativeTerminal, selected.route.id == route.id,
              let owner = selected.owner, let state = terminalStates[route.id],
              let sequence = state.beginNativeCheckpointAcknowledgment(revision: revision)
        else { return }
        do {
            try await owner.acknowledgeCheckpoint(sequence)
            guard nativeTerminal?.attempt == selected.attempt, nativeTerminal?.owner === owner,
                  state.checkpointRevision == revision else { return }
            state.finishNativeCheckpoint(ownClient: owner.clientID)
            cancelRestoreDeadline(for: route.id)
            connectionID = selected.attempt
            onlineSince = now()
            connectionPhase = .online
        } catch let failure as RemoteError where failure == .terminalOutputBehind || failure == .disconnected {
            // A write can fail while the reader still has a typed backlog notice buffered.
            return
        } catch {
            guard nativeTerminal?.attempt == selected.attempt, nativeTerminal?.owner === owner,
                  state.checkpointRevision == revision else { return }
            await cancelNativeRelayAttachment(route)
            terminalStates[route.id]?.recordRestoreFailure(error.localizedDescription)
            connectionPhase = .failed(error.localizedDescription)
        }
    }

    private func nativeRelayEnded(_ error: Error, route: TerminalRoute, attempt: UUID) {
        guard nativeTerminal?.attempt == attempt else { return }
        nativeTerminal?.task = nil
        pauseNativeConnection(route)
        let message: String
        switch error as? RemoteError {
        case .authenticationRequired, .authenticationRevoked, .wrongPeer:
            message = "This device no longer has access to the MyTerm server. Check your account approval."
        case .sessionUnavailable:
            message = RemoteError.sessionUnavailable.localizedDescription
        case .unsupportedVersion:
            message = "Update the MyTerm server to view this terminal."
        default:
            message = "The MyTerm server is unavailable. Check relay access and retry."
        }
        terminalStates[route.id]?.recordRestoreFailure(message)
        connectionPhase = .failed(message)
        traceAttach("native relay stopped", session: route.sessionID, "failure=\(Self.traceName(error))")
    }

    func attach(_ route: TerminalRoute, requestingFreshCheckpoint: Bool = false,
                usesLegacyVisibility: Bool = true) async {
        await withWorkspaceVisibilityLock {
            await attachLocked(route, requestingFreshCheckpoint: requestingFreshCheckpoint,
                               usesLegacyVisibility: usesLegacyVisibility)
        }
    }

    private func attachLocked(_ route: TerminalRoute,
                              requestingFreshCheckpoint: Bool,
                              usesLegacyVisibility: Bool) async {
        traceAttach("attach start", session: route.sessionID,
                    "legacyVisibility=\(usesLegacyVisibility) fresh=\(requestingFreshCheckpoint)")
        guard route.connectionID == selectedConnectionID else {
            traceAttach("attach refused: wrong peer", session: route.sessionID)
            errorMessage = RemoteError.wrongPeer.localizedDescription
            return
        }
        if usesLegacyVisibility {
            await exitWorkspaceVisibilityForLegacy(keeping: route.id)
        }
        if nativeTerminal?.route.id == route.id {
            await attachNativeRelay(route, refreshing: requestingFreshCheckpoint)
            return
        }

        do {
            guard let connection else { throw RemoteError.disconnected }
            if let existingIndex = visibleSessionOrder.firstIndex(of: route.id) {
                visibleSessionOrder.remove(at: existingIndex)
            }
            visibleSessionOrder.append(route.id)
            while visibleSessionOrder.count > 2 {
                let hidden = visibleSessionOrder.removeFirst()
                if workspaceVisibleSessions.contains(hidden) { continue }
                cancelLeaseRenewal(for: hidden)
                if let hiddenRoute = terminalStates[hidden]?.route {
                    try await connection.detach(hiddenRoute,
                                                leaseID: terminalStates[hidden]?.ownsControl == true
                                                    ? terminalStates[hidden]?.leaseID : nil)
                }
                cacheTerminalSurface(hidden)
            }
            let state = terminalStates[route.id] ?? restoredTerminalState(for: route)
            terminalStates[route.id] = state
            state.usesNativeRelay = false
            state.clearRestoreFailure()
            armRestoreDeadline(for: route)
            traceAttach("attach sending", session: route.sessionID)
            try await connection.attach(route, requestingFreshCheckpoint: requestingFreshCheckpoint)
            traceAttach("attach sent", session: route.sessionID)
        } catch {
            traceAttach("attach failed", session: route.sessionID, "error=\(Self.traceName(error))")
            errorMessage = error.localizedDescription
        }
    }

    var configuredWorkspaceTerminalIDs: Set<TerminalSurfaceID> {
        workspaceVisibleSessions
    }

    func configureVisibleWorkspaceTerminals(_ routes: [TerminalRoute],
                                            ownerID: UUID) async {
        await withWorkspaceVisibilityLock {
            await configureVisibleWorkspaceTerminalsLocked(routes, ownerID: ownerID)
        }
    }

    private func configureVisibleWorkspaceTerminalsLocked(
        _ routes: [TerminalRoute], ownerID: UUID
    ) async {
        var unique: [TerminalSurfaceID: TerminalRoute] = [:]
        for route in routes {
            guard route.connectionID == selectedConnectionID else {
                errorMessage = RemoteError.wrongPeer.localizedDescription
                return
            }
            unique[route.id] = route
        }
        let desired = Set(unique.keys)
        let removed = workspaceVisibleSessions.subtracting(desired)
        workspaceVisibleSessions = desired
        workspaceVisibilityOwnerID = ownerID
        let revision = UUID()
        workspaceVisibilityGeneration = revision

        for id in removed {
            await detachWorkspaceTerminal(id, revision: revision)
            guard workspaceVisibilityGeneration == revision else { return }
        }
        traceAttach("workspace panes configured", session: nil,
                    "panes=\(unique.count) removed=\(removed.count)")
        for route in unique.values {
            guard workspaceVisibilityGeneration == revision,
                  workspaceVisibleSessions.contains(route.id) else { return }
            await attachWorkspaceTerminal(route)
        }
    }

    func clearVisibleWorkspaceTerminals(ownerID: UUID) async {
        await withWorkspaceVisibilityLock {
            await clearVisibleWorkspaceTerminalsLocked(ownerID: ownerID)
        }
    }

    private func clearVisibleWorkspaceTerminalsLocked(ownerID: UUID) async {
        guard workspaceVisibilityOwnerID == ownerID else { return }
        let removed = workspaceVisibleSessions
        workspaceVisibleSessions.removeAll()
        let revision = UUID()
        workspaceVisibilityGeneration = revision
        for id in removed {
            await detachWorkspaceTerminal(id, revision: revision)
            guard workspaceVisibilityOwnerID == ownerID,
                  workspaceVisibilityGeneration == revision else { return }
        }
        guard workspaceVisibilityOwnerID == ownerID,
              workspaceVisibilityGeneration == revision else { return }
        workspaceVisibilityOwnerID = nil
    }

    private func exitWorkspaceVisibilityForLegacy(keeping retained: TerminalSurfaceID) async {
        guard workspaceVisibilityOwnerID != nil else { return }
        let removed = workspaceVisibleSessions.subtracting([retained])
        workspaceVisibleSessions.removeAll()
        workspaceVisibilityOwnerID = nil
        let revision = UUID()
        workspaceVisibilityGeneration = revision
        for id in removed {
            await detachWorkspaceTerminal(id, revision: revision)
            guard workspaceVisibilityOwnerID == nil,
                  workspaceVisibilityGeneration == revision else { return }
        }
    }

    private func attachWorkspaceTerminal(_ route: TerminalRoute) async {
        if nativeTerminal?.route.id == route.id {
            await attachNativeRelay(route, refreshing: false)
            return
        }
        await DiagnosticsLog.shared.record(category: "terminal", "attaching",
                                           detail: "session=\(DiagnosticsLog.short(route.sessionID))")
        // The surface is registered before anything can fail. A throw used to leave no state at
        // all, and the pane then sat on its "Attaching terminal" placeholder with nothing left to
        // retry, because the view only re-runs this when its visibility request changes.
        let state = terminalStates[route.id] ?? restoredTerminalState(for: route)
        state.route = route
        terminalStates[route.id] = state
        // Armed here as well as in the legacy path. Adaptive workspace panes only come through this
        // function, so a deadline set only over there would have left exactly those panes showing
        // "Restoring terminal…" for ever with no Retry, which is the case this is meant to catch.
        state.usesNativeRelay = false
        state.clearRestoreFailure()
        armRestoreDeadline(for: route)
        traceAttach("workspace attach sending", session: route.sessionID)
        do {
            guard let connection else { throw RemoteError.disconnected }
            try await connection.attach(route)
        } catch {
            traceAttach("workspace attach failed", session: route.sessionID,
                        "error=\(Self.traceName(error))")
            errorMessage = error.localizedDescription
        }
    }

    private func detachWorkspaceTerminal(_ id: TerminalSurfaceID, revision: UUID) async {
        if let selected = nativeTerminal, selected.route.id == id, !visibleSessionOrder.contains(id) {
            await cancelNativeRelayAttachment(selected.route)
            cacheTerminalSurface(id)
            return
        }
        guard !visibleSessionOrder.contains(id) else {
            traceAttach("workspace detach skipped: shown by a terminal screen", session: id.sessionID)
            return
        }
        traceAttach("workspace detach", session: id.sessionID)
        cancelLeaseRenewal(for: id)
        let state = terminalStates[id]
        if let connection, let route = state?.route {
            do {
                try await connection.detach(
                    route,
                    leaseID: state?.ownsControl == true ? state?.leaseID : nil
                )
            } catch { errorMessage = error.localizedDescription }
        }
        guard workspaceVisibilityGeneration == revision,
              !workspaceVisibleSessions.contains(id),
              !visibleSessionOrder.contains(id) else { return }
        cacheTerminalSurface(id)
    }

    func pasteImage(_ data: Data, route: TerminalRoute,
                    progress: (Double) -> Void = { _ in }) async throws {
        guard let surface = terminalStates[route.id], surface.ownsControl,
              let leaseID = surface.leaseID, let generation = surface.generation,
              !surface.isAwaitingCheckpoint, route.connectionID == selectedConnectionID,
              connectionPhase == .online,
              let uploadConnectionID = connectionID, let uploadConnection = connection else { throw RemoteError.disconnected }
        let prepared = try await CompanionImagePreparation.prepareForUpload(data)
        let data = prepared.data
        let contentType = prepared.contentType
        let transferID = UUID()
        let chunkSize = RemoteImageChunkPayload.maximumChunkBytes
        let chunkCount = (data.count + chunkSize - 1) / chunkSize
        var didStartTransfer = false
        do {
            for index in 0..<chunkCount {
                try Task.checkCancellation()
                guard connectionID == uploadConnectionID, selectedConnectionID == route.connectionID,
                      connectionPhase == .online, !surface.isAwaitingCheckpoint, surface.ownsControl,
                      surface.leaseID == leaseID, surface.generation == generation else {
                    throw RemoteError.disconnected
                }
                let start = index * chunkSize
                let chunk = try RemoteImageChunkPayload(
                    transferID: transferID, leaseID: leaseID, generation: generation,
                    contentType: contentType, chunkIndex: index, chunkCount: chunkCount,
                    totalBytes: data.count,
                    bytes: data.subdata(in: start..<min(start + chunkSize, data.count))
                )
                let currentRoute = surface.route
                didStartTransfer = true
                _ = try await uploadConnection.command(.terminalPasteImageChunk, metadata: MessageMetadata(
                    hostID: currentRoute.hostID, sessionID: currentRoute.sessionID,
                    workspaceID: currentRoute.workspaceID,
                    groupID: currentRoute.groupID, tabID: currentRoute.tabID
                ), payload: try JSONEncoder().encode(chunk))
                progress(Double(index + 1) / Double(chunkCount))
            }
        } catch {
            let uploadError = error
            if didStartTransfer {
                let currentRoute = surface.route
                let cleanup = Task.detached {
                    guard await uploadConnection.supports(RemoteImageAbortPayload.capability) else { return }
                    _ = try await uploadConnection.command(.terminalAbortImage, metadata: MessageMetadata(
                        hostID: currentRoute.hostID, sessionID: currentRoute.sessionID,
                        workspaceID: currentRoute.workspaceID, groupID: currentRoute.groupID, tabID: currentRoute.tabID
                    ), payload: JSONEncoder().encode(RemoteImageAbortPayload(transferID: transferID)))
                }
                // The upload task is cancelled; a separate task lets authenticated cleanup finish.
                do { try await cleanup.value }
                catch { await DiagnosticsLog.shared.record(category: "image", "Partial upload cleanup failed: \(error.localizedDescription)") }
            }
            throw uploadError
        }
    }

    func refreshTerminal(_ route: TerminalRoute) async {
        await attach(route, requestingFreshCheckpoint: true, usesLegacyVisibility: false)
    }

    func detach(_ route: TerminalRoute) async {
        await withWorkspaceVisibilityLock { await detachLocked(route) }
    }

    private func cancelNativeRelayAttachment(_ route: TerminalRoute) async {
        guard let selected = nativeTerminal, selected.route.id == route.id else { return }
        cancelRestoreDeadline(for: route.id)
        let stopped = UUID()
        nativeTerminal?.attempt = stopped
        nativeTerminal?.owner = nil
        terminalStates[route.id]?.nativeConnectionInterrupted()
        connectionID = nil
        connectionPhase = .disconnected
        selected.task?.cancel()
        await selected.task?.value
        guard nativeTerminal?.attempt == stopped else { return }
        nativeTerminal?.task = nil
    }

    func closeNativeTerminalForInventory() async {
        await withWorkspaceVisibilityLock {
            guard path.isEmpty, let route = nativeTerminal?.route else { return }
            await cancelNativeRelayAttachment(route)
        }
    }

    private func detachLocked(_ route: TerminalRoute) async {
        if nativeTerminal?.route.id == route.id, !workspaceVisibleSessions.contains(route.id) {
            await cancelNativeRelayAttachment(route)
            cacheTerminalSurface(route.id)
            return
        }
        visibleSessionOrder.removeAll { $0 == route.id }
        if workspaceVisibleSessions.contains(route.id) {
            traceAttach("detach skipped: shown in a workspace pane", session: route.sessionID)
            return
        }
        traceAttach("detach", session: route.sessionID)
        cancelLeaseRenewal(for: route.id)
        guard let connection else {
            cacheTerminalSurface(route.id)
            return
        }
        do {
            let state = terminalStates[route.id]
            let lease = state?.ownsControl == true ? state?.leaseID : nil
            try await connection.detach(state?.route ?? route, leaseID: lease)
        } catch { errorMessage = error.localizedDescription }
        cacheTerminalSurface(route.id)
    }

    private func withWorkspaceVisibilityLock(
        _ operation: () async -> Void
    ) async {
        guard await workspaceVisibilityGate.acquire() else {
            traceAttach("visibility lock abandoned: task cancelled while queued", session: nil)
            return
        }
        // `operation` never throws, so control always reaches the release below.
        if !Task.isCancelled {
            await operation()
        } else {
            traceAttach("visibility lock skipped: task cancelled", session: nil)
        }
        await workspaceVisibilityGate.release()
    }

    func setSecondaryTerminal(_ route: TerminalRoute?) async {
        let previous = secondaryTerminal
        guard previous?.id != route?.id else {
            secondaryTerminal = route
            return
        }
        if let previous { await detach(previous) }
        secondaryTerminal = route
        if let route { await attach(route) }
    }

    func terminalScreenRoutes(_ primary: TerminalRoute, includesSecondary: Bool) -> [TerminalRoute] {
        guard includesSecondary, let secondary = secondaryTerminal,
              secondary.id != primary.id else { return [primary] }
        return [primary, secondary]
    }

    func selectPrimaryTerminal(_ route: TerminalRoute,
                               replacing current: TerminalRoute) async {
        guard route.connectionID == selectedConnectionID,
              current.connectionID == selectedConnectionID else {
            errorMessage = RemoteError.wrongPeer.localizedDescription
            return
        }
        await setSecondaryTerminal(nil)
        guard route.connectionID == selectedConnectionID,
              let index = path.indices.last,
              case .terminal(let visible) = path[index],
              visible.id == current.id else { return }
        path[index] = .terminal(route)
    }

    func terminalScreenDidDisappear(_ route: TerminalRoute,
                                    secondary: TerminalRoute?,
                                    includesSecondary: Bool = true) async {
        // Disappearance tasks can outlive their view. A former primary or secondary
        // may already be visible in the replacement screen when cleanup runs.
        func isCurrentlyPresented(_ id: TerminalSurfaceID) -> Bool {
            guard case .terminal(let visible) = path.last else { return false }
            return visible.id == id || (includesSecondary && secondaryTerminal?.id == id)
        }
        // Checked only once the lock is held. A return to this session can queue its attach
        // first, and a check made before waiting would then detach the session now on screen.
        await withWorkspaceVisibilityLock {
            traceAttach("screen disappeared", session: route.sessionID,
                        "stillPresented=\(isCurrentlyPresented(route.id))")
            if !isCurrentlyPresented(route.id) { await detachLocked(route) }
            if let secondary, !isCurrentlyPresented(secondary.id) { await detachLocked(secondary) }
        }
    }

    func sendInput(_ data: Data, route: TerminalRoute) async {
        if let selected = nativeTerminal, selected.route.id == route.id {
            do {
                guard let owner = selected.owner, let state = terminalStates[route.id],
                      state.ownsControl, !state.isControlRequestPending else {
                    throw RemoteError.controlDenied
                }
                try await owner.sendInput(data)
            } catch { errorMessage = error.localizedDescription }
            return
        }
        guard let state = terminalStates[route.id], state.ownsControl,
              !state.isAwaitingCheckpoint, let lease = state.leaseID,
              let generation = state.generation else { return }
        do {
            guard route.connectionID == selectedConnectionID, let connection else { throw RemoteError.disconnected }
            try await connection.sendInput(data, route: route, leaseID: lease, generation: generation)
        }
        catch { errorMessage = error.localizedDescription }
    }

    /// Take control automatically: a terminal this device opens takes control once. When both
    /// devices show it, the one that typed last has control, so this does not ask again until the
    /// terminal is opened or focused again. Leaving the terminal detaches it, which releases control.
    func takeControlOnView(_ route: TerminalRoute, takesControlAutomatically: Bool) async {
        guard takesControlAutomatically, let state = terminalStates[route.id],
              !state.usesNativeRelay, state.takesControlOnView else { return }
        await requestControl(state.controllerConnectionID == nil ? .acquire : .takeover, route: route,
                             automatic: true)
    }

    /// Keys typed in a terminal view. With Take control automatically off this is `sendInput`.
    /// - Parameter asksForControl: false for a key release or repeat, which goes with a held press
    ///   but does not start a takeover.
    func sendTypedInput(_ data: Data, route: TerminalRoute, takesControlAutomatically: Bool,
                        asksForControl: Bool = true) async {
        guard let state = terminalStates[route.id] else { return }
        if state.usesNativeRelay {
            guard state.ownsControl, !state.isAwaitingCheckpoint else { return }
            await sendInput(data, route: route)
            return
        }
        guard takesControlAutomatically else {
            await sendInput(data, route: route)
            return
        }
        switch state.receiveTypedInput(data, asksForControl: asksForControl) {
        case .send(let bytes):
            await sendInput(bytes, route: route)
        case .requestControl:
            await requestControl(state.controllerConnectionID == nil ? .acquire : .takeover, route: route,
                                 automatic: true)
        case .held, .dropped:
            break
        }
    }

    /// An automatic request the Mac never answers must not leave keys waiting to be sent much
    /// later, or the pane waiting for an answer. Only this surface's current request expires: the
    /// same terminal opened again has a new surface, and a later request has a new serial.
    private func expireControlRequest(_ route: TerminalRoute) {
        guard let state = terminalStates[route.id] else { return }
        let serial = state.controlRequestSerial
        Task { [weak state] in
            try? await Task.sleep(for: Self.heldInputTimeout)
            state?.expireControlRequest(serial: serial)
        }
    }

    static let heldInputTimeout: Duration = .seconds(5)

    /// Releases the held keys in the task that sends them. A key typed earlier whose task runs
    /// first then sends them ahead of itself, so the keys keep their order.
    private func sendAcceptedInput(_ route: TerminalRoute) {
        guard terminalStates[route.id]?.heldInput.isHolding == true else { return }
        Task {
            guard let bytes = terminalStates[route.id]?.releaseAcceptedInput() else { return }
            await sendInput(bytes, route: route)
        }
    }

    func insertComposedText(_ text: String, appendReturn: Bool, route: TerminalRoute) async throws {
        if let selected = nativeTerminal, selected.route.id == route.id {
            guard let owner = selected.owner, let state = terminalStates[route.id], state.ownsControl else {
                throw TerminalComposerError.requiresControl
            }
            let bytes = try TerminalComposerDraft.pasteBytes(text, bracketed: state.bracketedPasteMode,
                                                          appendReturn: appendReturn)
            try await owner.sendInput(bytes)
            state.resumeFollowingOutput()
            return
        }

        guard let state = terminalStates[route.id], state.ownsControl,
              !state.isAwaitingCheckpoint, let lease = state.leaseID,
              let generation = state.generation else { throw TerminalComposerError.requiresControl }
        guard route.connectionID == selectedConnectionID, connectionPhase == .online,
              let connection else { throw TerminalComposerError.connectionUnavailable }
        let bytes = try TerminalComposerDraft.pasteBytes(text,
            bracketed: state.bracketedPasteMode, appendReturn: appendReturn)
        // One input message keeps paste delimiters, text and optional Return together.
        try await connection.sendInput(bytes, route: state.route, leaseID: lease, generation: generation)
        state.resumeFollowingOutput()
    }

    func resize(columns: Int, rows: Int, route: TerminalRoute) async {
        guard let state = terminalStates[route.id], state.ownsControl,
              !state.isAwaitingCheckpoint, let lease = state.leaseID,
              let generation = state.generation else { return }
        do {
            guard route.connectionID == selectedConnectionID, let connection else { throw RemoteError.disconnected }
            try await connection.resize(columns: columns, rows: rows, route: route,
                                        leaseID: lease, generation: generation)
        } catch { errorMessage = error.localizedDescription }
    }

    func resizeNative(_ geometry: NativeTerminalResize, route: TerminalRoute) async {
        guard route.connectionID == selectedConnectionID,
              let selected = nativeTerminal, selected.route.id == route.id,
              let owner = selected.owner, let state = terminalStates[route.id],
              state.ownsControl, !state.isAwaitingCheckpoint else { return }
        do {
            try await owner.resize(columns: geometry.columns, rows: geometry.rows,
                                   cellWidth: geometry.cellWidth, cellHeight: geometry.cellHeight)
        } catch {
            guard nativeTerminal?.attempt == selected.attempt, state.ownsControl else { return }
            errorMessage = error.localizedDescription
        }
    }

    /// Sends the collected diagnostics to the paired Mac, where they are easier to get at than
    /// on the phone. Silent by design: this runs on a timer and a failure is not worth an alert.
    @discardableResult
    func uploadDiagnostics() async -> DiagnosticsUploadOutcome {
        guard let hostID = selectedHostID, connection != nil else {
            // Recorded, because this branch said nothing at all: a Send that failed left no trace in
            // the very log it was trying to send, which is why repeated failures were invisible.
            await DiagnosticsLog.shared.record(category: "diagnostics", "send to Mac skipped",
                                               detail: "no Mac open in this scene")
            return .notConnected
        }
        guard let compressed = await DiagnosticsLog.shared.compressedForUpload() else {
            await DiagnosticsLog.shared.record(category: "diagnostics", "send to Mac skipped",
                                               detail: "nothing recorded yet")
            return .nothingRecorded
        }
        do {
            let payload = try RemoteDiagnosticsPayload(
                deviceName: UIDevice.current.name,
                capturedAt: .now,
                compressed: compressed
            )
            _ = try await command(.diagnosticsUpload,
                                  metadata: MessageMetadata(hostID: hostID),
                                  payload: try JSONEncoder().encode(payload))
            await DiagnosticsLog.shared.record(category: "diagnostics", "sent to Mac",
                                               detail: "bytes=\(compressed.count)")
            return .sent(bytes: compressed.count)
        } catch {
            await DiagnosticsLog.shared.record(category: "diagnostics", "send to Mac failed",
                                               detail: error.localizedDescription)
            return .failed(error.localizedDescription)
        }
    }

    /// - Parameter automatic: Take control automatically asked, not the person. The request then
    ///   applies only while the control this device last saw is still current, and it expires
    ///   after `heldInputTimeout` without an answer.
    func requestControl(_ action: ControlAction, route: TerminalRoute, automatic: Bool = false) async {
        if let selected = nativeTerminal, selected.route.id == route.id {
            guard !automatic, action != .renew, let state = terminalStates[route.id],
                  !state.isAwaitingCheckpoint, !state.isControlRequestPending, let owner = selected.owner,
                  let observed = state.nativeController else { return }
            state.beginNativeControlRequest(take: action != .release)
            expireControlRequest(route)
            do {
                try await owner.setControl(action != .release, observed: observed)
            } catch {
                guard nativeTerminal?.attempt == selected.attempt, nativeTerminal?.owner === owner else { return }
                state.nativeControlWasDenied()
                state.controlRequestFailed()
                errorMessage = RemoteError.controlDenied.localizedDescription
            }
            return
        }
        let state = terminalStates[route.id]
        // Read before the first suspension: the request is about the control this device saw when
        // it asked, and a control update that lands meanwhile must not change it.
        let leaseAtRequest = state?.leaseID
        let requestID = UUID()
        if action != .renew {
            state?.beginUserControlRequest(requestID: requestID, supersedesHeldInput: !automatic)
            if automatic { expireControlRequest(route) }
            await DiagnosticsLog.shared.record(
                category: "control", "requested \(action)",
                detail: "session=\(DiagnosticsLog.short(route.sessionID))")
        }
        do {
            guard route.connectionID == selectedConnectionID, let connection else { throw RemoteError.disconnected }
            try await connection.requestControl(
                action, route: route, leaseID: leaseAtRequest,
                observed: automatic ? ObservedControl(leaseID: leaseAtRequest) : nil,
                requestID: requestID)
        } catch {
            state?.controlRequestFailed()
            errorMessage = error.localizedDescription
        }
    }

    func command(_ operation: CommandOperation, metadata: MessageMetadata,
                 payload: Data) async throws -> Data? {
        guard metadata.hostID == selectedHostID else { throw RemoteError.wrongPeer }
        if let commandOverride { return try await commandOverride(operation, metadata, payload) }
        guard let connection else { throw RemoteError.disconnected }
        return try await connection.command(operation, metadata: metadata, payload: payload)
    }

    func isCurrentConnection(_ generation: UUID) -> Bool { connectionGeneration == generation }

    func macName(for connectionID: SavedConnectionID) -> String {
        activeHost?.connectionID == connectionID ? activeHost?.name ?? "the Mac" : "the Mac"
    }

    /// nil unless the live connection's Mac advertised that it can carry conversations.
    func conversationSender() async -> HostConversationTransport.Sender? {
        guard connectionPhase == .online, let connection,
              await connection.supports(ConversationTunnelParameters.capability) else { return nil }
        return { [weak connection] parameters in
            guard let connection else { throw RemoteError.disconnected }
            try await connection.sendConversationTunnel(parameters)
        }
    }

    func routeNotification(_ destination: NotificationDestination) {
        pendingNotification = destination
        selectedConnectionID = destination.connectionID
        selectedWorkspaceID = destination.workspaceID
        // Only against a list this connection sent. Resolving against one retained from before a
        // reconnect would not find a workspace the Mac has opened since, and not finding it drops
        // the notification for good; staying pending lets the next list route it.
        if activeHost?.connectionID == destination.connectionID, hasFreshProjection,
           let projection {
            resolveNotification(in: projection)
        }
    }

    private func consume(_ event: CompanionConnectionEvent, generation: UUID) async {
        guard connectionGeneration == generation else { return }
        switch event {
        case .phase(let phase):
            connectionPhase = phase
            // Only the arrival time is recorded here. Whether this connection counts as a success
            // is decided when it ends, by how long it lasted.
            if phase == .online, onlineSince == nil { onlineSince = now() }
            if phase == .online {
                await attachMacConversationLink()
                resumePendingBinds()
            }
        case .connectionID(let id):
            connectionID = id
            Task { await DiagnosticsLog.shared.record(category: "connection", "connected",
                                                      detail: "connection=\(DiagnosticsLog.short(id))") }
        case .workspaces(let projection):
            self.projection = projection
            hasFreshProjection = true
            if let connectionID = activeHost?.connectionID {
                TerminalDraftStore.shared.pruneClosedTerminals(for: connectionID, projection: projection)
            }
            await applyConversations(in: projection)
            guard connectionGeneration == generation else { return }
            await reconcileRoutes(in: projection)
            guard connectionGeneration == generation else { return }
            resolveNotification(in: projection)
        case .checkpoint(let route, let checkpoint):
            traceAttach("checkpoint received", session: route.sessionID, "bytes=\(checkpoint.bytes.count)")
            let state = terminalStates[route.id] ?? restoredTerminalState(for: route)
            terminalStates[route.id] = state
            state.route = route
            let heldBeforeCheckpoint = state.ownsControl
            state.apply(checkpoint: checkpoint)
            // The restore landed, so the retry budget and the deadline start over.
            attachRetries.removeValue(forKey: route.id)
            cancelRestoreDeadline(for: route.id)
            // Renewal stopped while the buffer was stale. A lease this device still holds has to
            // start renewing again here, or it lapses on the Mac and control is lost after all.
            updateLeaseRenewal(for: state)
            if heldBeforeCheckpoint != state.ownsControl {
                await DiagnosticsLog.shared.record(
                    category: "control",
                    state.ownsControl ? "control restored with checkpoint" : "lease expired during resync",
                    detail: "session=\(DiagnosticsLog.short(route.sessionID))")
            }
        case .output(let route, let output):
            guard let state = terminalStates[route.id] else { return }
            state.route = route
            if !state.append(output: output) {
                let buffered = state.bufferedOutputBytes
                if state.invalidateForCheckpoint() {
                    await DiagnosticsLog.shared.record(
                        category: "terminal", "output gap, resyncing",
                        detail: "session=\(DiagnosticsLog.short(route.sessionID))"
                            + " buffered=\(buffered)")
                    cancelLeaseRenewal(for: route.id)
                    await refreshTerminal(route)
                }
            }
        case .control(let route, let control):
            let state = terminalStates[route.id] ?? restoredTerminalState(for: route)
            terminalStates[route.id] = state
            state.route = route
            let heldBefore = state.ownsControl
            if !state.apply(control: control, ownConnectionID: connectionID) {
                await DiagnosticsLog.shared.record(
                    category: "control", "generation mismatch, resyncing",
                    detail: "session=\(DiagnosticsLog.short(route.sessionID))")
                if state.invalidateForCheckpoint() {
                    cancelLeaseRenewal(for: route.id)
                    await refreshTerminal(route)
                }
                return
            }
            updateLeaseRenewal(for: state)
            sendAcceptedInput(route)
            if heldBefore != state.ownsControl {
                await DiagnosticsLog.shared.record(
                    category: "control", state.ownsControl ? "control granted" : "control lost",
                    detail: "session=\(DiagnosticsLog.short(route.sessionID))"
                        + " controller=\(DiagnosticsLog.short(control.controllerConnectionID))")
            }
        case .activity(let sessionID, let state):
            terminalStates.first(where: { $0.key.sessionID == sessionID })?.value.activity = state
        case .error(let metadata, let error):
            // Only the denial of this device's own request ends it. A denial of a renewal or of
            // input under a retired lease is about other traffic and keeps a takeover's keys.
            if error.code == "control_denied", let sessionID = metadata.sessionID,
               let requestID = metadata.requestID {
                terminalStates.first(where: { $0.key.sessionID == sessionID })?
                    .value.controlRequestFailed(requestID: requestID)
            }
            if error.code == Self.attachRetryableCode, let sessionID = metadata.sessionID {
                await retryAttach(sessionID: sessionID, reason: error.message)
                // Handled for this terminal; a banner across the whole app would be noise.
                return
            }
            errorMessage = error.message
        }
    }

    /// Matches the host's `CompanionHostModel.attachRetryableCode`.
    private static let attachRetryableCode = "attach_retry"
    private static let maximumAttachRetries = 2
    /// How long a terminal may sit waiting for a checkpoint before the UI stops calling it progress.
    /// Comfortably longer than a large checkpoint over a slow link, short enough to not look hung.
    private static let restoreDeadline: Duration = .seconds(45)

    /// A session the Mac could not restore gets a bounded retry before the surface is marked failed,
    /// because the usual cause is transient: the session was producing output faster than the attach
    /// could flush it.
    private func retryAttach(sessionID: UUID, reason: String) async {
        guard let entry = terminalStates.first(where: { $0.key.sessionID == sessionID }) else { return }
        let attempts = attachRetries[entry.key, default: 0]
        guard attempts < Self.maximumAttachRetries else {
            cancelRestoreDeadline(for: entry.key)
            entry.value.recordRestoreFailure(reason)
            // Spent, so the budget is cleared rather than left at the limit: an explicit Retry has
            // to get its own attempts instead of giving up on the first error it meets.
            attachRetries.removeValue(forKey: entry.key)
            await DiagnosticsLog.shared.record(
                category: "terminal", "attach gave up",
                detail: "session=\(DiagnosticsLog.short(sessionID)) attempts=\(attempts)")
            return
        }
        attachRetries[entry.key] = attempts + 1
        await DiagnosticsLog.shared.record(
            category: "terminal", "re-attaching after host error",
            detail: "session=\(DiagnosticsLog.short(sessionID)) attempt=\(attempts + 1)")
        // `refreshTerminal`, not `attach`: the default visibility path runs
        // `exitWorkspaceVisibilityForLegacy`, which detaches every other visible workspace terminal.
        // Retrying one pane would have taken the siblings down with it, which is the opposite of
        // keeping a failure to one terminal.
        await refreshTerminal(entry.value.route)
    }

    /// Retry for one terminal, from the pane's own button. Reconnects first when the connection is
    /// down, because an attach cannot do anything without one: it would throw `disconnected` and set
    /// a global error, leaving the button dead in exactly the case it exists for.
    func retryTerminal(_ route: TerminalRoute) async {
        attachRetries.removeValue(forKey: route.id)
        terminalStates[route.id]?.clearRestoreFailure()
        if nativeTerminal?.route.id == route.id {
            await withWorkspaceVisibilityLock {
                guard selectedConnectionID == route.connectionID else { return }
                await attachNativeRelay(route, refreshing: true)
            }
            return
        }
        if connectionPhase.isDown {
            guard let services,
                  let host = services.savedHosts.first(where: { $0.connectionID == route.connectionID })
            else { return }
            // Resets the reconnect budget too, so a connection that had run out of retries starts
            // over rather than refusing on the spot.
            await connect(to: host, services: services)
            return
        }
        await refreshTerminal(route)
    }

    private func armRestoreDeadline(for route: TerminalRoute, nativeAttempt: UUID? = nil) {
        restoreDeadlines.removeValue(forKey: route.id)?.cancel()
        restoreDeadlines[route.id] = Task { [weak self] in
            do { try await Task.sleep(for: Self.restoreDeadline) }
            catch { return }
            guard let self, let state = self.terminalStates[route.id],
                  state.isAwaitingCheckpoint else { return }
            if let nativeAttempt {
                guard self.nativeTerminal?.attempt == nativeAttempt else { return }
                self.restoreDeadlines.removeValue(forKey: route.id)
                self.nativeTerminal?.didTimeOut = true
                self.nativeTerminal?.connectionTask?.cancel()
                return
            }
            self.restoreDeadlines.removeValue(forKey: route.id)
            let failure = "This terminal did not finish restoring."
            state.recordRestoreFailure(failure)
            await DiagnosticsLog.shared.record(
                category: "terminal", "restore timed out",
                detail: "session=\(DiagnosticsLog.short(route.sessionID))")
        }
    }

    private func cancelRestoreDeadline(for id: TerminalSurfaceID) {
        restoreDeadlines.removeValue(forKey: id)?.cancel()
    }

    private func disableAllInput() {
        cancelAllLeaseRenewals()
        for state in terminalStates.values { state.clearControl() }
    }

    private func updateLeaseRenewal(for state: TerminalSurfaceState) {
        let surfaceID = state.route.id
        guard state.ownsControl else {
            cancelLeaseRenewal(for: surfaceID)
            return
        }
        guard leaseRenewals[surfaceID] == nil else { return }
        let renewalID = UUID()
        let fence = connectionGeneration
        // A lease carried through a resync can have less than the renewal interval left on it,
        // so the first renewal waits only as long as that lease actually has.
        let firstDelay = min(10, max(0, state.controlExpiresAt?.timeIntervalSinceNow ?? 10) / 2)
        let task = Task { [weak self] in
            var delay = firstDelay
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { break }
                delay = 10
                guard let self,
                      await self.renewControlIfCurrent(surfaceID: surfaceID,
                                                       connectionFence: fence) else { break }
            }
            self?.finishLeaseRenewal(surfaceID: surfaceID, renewalID: renewalID)
        }
        leaseRenewals[surfaceID] = LeaseRenewal(id: renewalID, task: task)
    }

    private func renewControlIfCurrent(surfaceID: TerminalSurfaceID,
                                       connectionFence: UUID) async -> Bool {
        guard connectionGeneration == connectionFence,
              let currentConnectionID = connectionID,
              let state = terminalStates[surfaceID],
              let leaseID = state.leaseID,
              let generation = state.generation,
              state.hasRenewableControl(connectionID: currentConnectionID,
                                        leaseID: leaseID,
                                        generation: generation),
              let connection else { return false }
        do {
            try await connection.requestControl(.renew, route: state.route, leaseID: leaseID)
            return true
        } catch {
            state.clearControl()
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func finishLeaseRenewal(surfaceID: TerminalSurfaceID, renewalID: UUID) {
        guard leaseRenewals[surfaceID]?.id == renewalID else { return }
        leaseRenewals.removeValue(forKey: surfaceID)
    }

    private func cancelLeaseRenewal(for surfaceID: TerminalSurfaceID) {
        leaseRenewals.removeValue(forKey: surfaceID)?.task.cancel()
    }

    private func cancelAllLeaseRenewals() {
        let renewals = leaseRenewals.values
        leaseRenewals.removeAll()
        for renewal in renewals { renewal.task.cancel() }
    }

    private func handleConnectionFailure(_ error: Error, generation: UUID) {
        guard connectionGeneration == generation else { return }
        connection = nil
        connectionID = nil
        disableAllInput()
        Task { await suspendMacConversationLink() }
        connectionPhase = .failed(error.localizedDescription)
        // The message is the relay's or the system's own wording, not user content.
        Task { await DiagnosticsLog.shared.record(category: "connection", "dropped",
                                                  detail: error.localizedDescription) }
        if let remote = error as? RemoteError,
           remote == .authenticationRequired || remote == .authenticationRevoked {
            return
        }
        // How long this connection lasted decides whether it counted. Reaching `.online` does not,
        // because that happens before the Mac has answered.
        let onlineFor = onlineSince.map { now() - $0 }
        onlineSince = nil
        if ReconnectBackoff.countsAsStable(onlineFor: onlineFor) {
            reconnectAttempt = 0
            retryingSince = nil
        }
        guard isSceneActive, let activeHost, let services else { return }
        let retryingFor = retryingSince.map { now() - $0 } ?? .zero
        guard !ReconnectBackoff.hasGivenUp(retryingFor: retryingFor) else {
            // Stays given up until something asks again. `setSceneActive` and an explicit reconnect
            // both call `connect`, which resets the budget, so this is no longer a dead end: before,
            // the phase stayed `.failed` and nothing could get back out of it.
            Task { await DiagnosticsLog.shared.record(
                category: "connection", "gave up reconnecting",
                detail: "after=\(retryingFor) attempts=\(reconnectAttempt)") }
            return
        }
        if retryingSince == nil { retryingSince = now() }
        reconnectAttempt += 1
        let delay = ReconnectBackoff.delay(forAttempt: reconnectAttempt)
        let attempt = reconnectAttempt
        Task { await DiagnosticsLog.shared.record(
            category: "connection", "reconnecting",
            detail: "attempt=\(attempt) in=\(delay) lasted=\(onlineFor.map(String.init(describing:)) ?? "never online")") }
        let expectedConnection = activeHost.connectionID
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self, self.isSceneActive,
                  self.selectedConnectionID == expectedConnection else { return }
            self.reconnectTask = nil
            await self.connect(to: activeHost, services: services, resetBackoff: false)
        }
    }

    private func resolveNotification(in projection: RemoteWorkspaceProjection) {
        guard let destination = pendingNotification,
              destination.connectionID == selectedConnectionID else { return }
        guard let workspaceID = destination.workspaceID,
              let workspace = projection.workspaces.first(where: { $0.id.rawValue == workspaceID }) else {
            pendingNotification = nil
            return
        }
        selectedWorkspaceID = workspaceID
        guard let tabID = destination.tabID,
              let group = workspace.groups.first(where: { group in
                  group.tabs.contains(where: { $0.id.rawValue == tabID })
              }),
              let tab = group.tabs.first(where: { $0.id.rawValue == tabID }) else {
            path.removeAll()
            pendingNotification = nil
            return
        }
        switch tab.kind {
        case .terminal:
            guard let sessionID = destination.sessionID ?? tab.terminalSessionID?.rawValue else {
                path.removeAll()
                break
            }
            path = [.terminal(TerminalRoute(connectionID: destination.connectionID,
                                            workspaceID: workspaceID,
                                            groupID: group.id.rawValue,
                                            tabID: tabID, sessionID: sessionID,
                                            title: tab.title))]
        case .browser:
            path = [.browser(BrowserRoute(connectionID: destination.connectionID,
                                          workspaceID: workspaceID,
                                          groupID: group.id.rawValue,
                                          tabID: tabID, title: tab.title,
                                          url: tab.browserURL))]
        case .conversation:
            if let route = conversationRoute(for: tab, groupID: group.id, workspaceID: workspace.id,
                                             connectionID: destination.connectionID) {
                path = [.conversation(route)]
            } else {
                path.removeAll()
            }
        }
        rememberOnScreen(PaneSelection(groupID: group.id, tabID: tab.id), in: workspace.id)
        pendingNotification = nil
    }

    func reconcileRoutes(in projection: RemoteWorkspaceProjection) async {
        await withWorkspaceVisibilityLock {
            reconcileRoutesLocked(in: projection)
        }
    }

    private func reconcileRoutesLocked(in projection: RemoteWorkspaceProjection) {
        var removed: [TerminalSurfaceID] = []
        for (id, state) in terminalStates {
            guard let updated = terminalRoute(sessionID: state.route.sessionID,
                                              connectionID: state.route.connectionID,
                                              projection: projection) else {
                state.clearControl()
                removed.append(id)
                continue
            }
            state.route = updated
            path = path.map { route in
                if case .terminal(let existing) = route, existing.id == updated.id {
                    return .terminal(updated)
                }
                return route
            }
        }
        // A compact screen remembers the secondary route after detaching its surface.
        if let secondaryTerminal, secondaryTerminal.connectionID == selectedConnectionID {
            let updated = terminalRoute(sessionID: secondaryTerminal.sessionID,
                                        connectionID: secondaryTerminal.connectionID,
                                        projection: projection)
            self.secondaryTerminal = updated
            if updated == nil {
                recentTerminalStates.removeValue(forKey: secondaryTerminal.id)
                recentTerminalOrder.removeAll { $0 == secondaryTerminal.id }
            }
        }
        if !removed.isEmpty {
            for id in removed {
                traceAttach("surface removed: session gone from the Mac", session: id.sessionID)
                terminalStates.removeValue(forKey: id)
            }
            visibleSessionOrder.removeAll { removed.contains($0) }
            workspaceVisibleSessions.subtract(removed)
            workspaceVisibilityGeneration = UUID()
            path.removeAll { route in
                if case .terminal(let terminal) = route { return removed.contains(terminal.id) }
                return false
            }
            errorMessage = "A terminal that was open here is no longer available on the Mac."
        }

        var removedBrowser = false
        path = path.compactMap { route in
            guard case .browser(let existing) = route,
                  existing.connectionID == selectedConnectionID else { return route }
            guard let updated = browserRoute(tabID: existing.tabID,
                                             connectionID: existing.connectionID,
                                             projection: projection) else {
                removedBrowser = true
                return nil
            }
            return .browser(updated)
        }
        if removedBrowser {
            errorMessage = "A browser tab that was open here is no longer available on the Mac."
        }

        var removedConversation = false
        path = path.compactMap { route in
            guard case .conversation(let existing) = route, let tabID = existing.tabID,
                  let connectionID = selectedConnectionID else { return route }
            guard let updated = conversationRoute(tabID: TabID(rawValue: tabID),
                                                  connectionID: connectionID, projection: projection) else {
                // Left out of a list too big to send, it is still open on the Mac.
                if projection.conversationsOmitted == true { return route }
                removedConversation = true
                return nil
            }
            return .conversation(updated)
        }
        if removedConversation {
            errorMessage = "A conversation that was open here is no longer available on the Mac."
        }
    }

    private func terminalRoute(sessionID: UUID, connectionID: SavedConnectionID,
                               projection: RemoteWorkspaceProjection) -> TerminalRoute? {
        for workspace in projection.workspaces {
            for group in workspace.groups {
                if let tab = group.tabs.first(where: { $0.terminalSessionID?.rawValue == sessionID }) {
                    return TerminalRoute(connectionID: connectionID,
                                         workspaceID: workspace.id.rawValue,
                                         groupID: group.id.rawValue,
                                         tabID: tab.id.rawValue,
                                         sessionID: sessionID, title: tab.title)
                }
            }
        }
        return nil
    }

    private func browserRoute(tabID: UUID, connectionID: SavedConnectionID,
                              projection: RemoteWorkspaceProjection) -> BrowserRoute? {
        for workspace in projection.workspaces {
            for group in workspace.groups {
                if let tab = group.tabs.first(where: {
                    $0.id.rawValue == tabID && $0.kind == .browser
                }) {
                    return BrowserRoute(connectionID: connectionID,
                                        workspaceID: workspace.id.rawValue,
                                        groupID: group.id.rawValue,
                                        tabID: tabID, title: tab.title,
                                        url: tab.browserURL)
                }
            }
        }
        return nil
    }
}

struct NativeTerminalContinuity: Sendable {
    private var shellPID: UInt32?

    mutating func accept(shellPID: UInt32, checkpointSequence: UInt64, displayedSequence: UInt64) throws {
        if let expected = self.shellPID {
            guard shellPID == expected else { throw RemoteError.sessionUnavailable }
            guard checkpointSequence >= displayedSequence else { throw RemoteError.invalidMessage }
        }
        self.shellPID = shellPID
    }
}

@MainActor
@Observable
final class TerminalSurfaceState {
    enum RenderUpdate: Equatable {
        case output(Data)
        case geometry(columns: Int, rows: Int)
    }

    var route: TerminalRoute
    var isFollowingOutput = true
    var followOutputRevision = 0
    var showsHorizontalScrollHint = false
    var bracketedPasteMode = false
    @ObservationIgnored var viewport: TerminalViewportState?
    @ObservationIgnored var lastPreviewText: String?

    func resumeFollowingOutput() {
        isFollowingOutput = true
        followOutputRevision += 1
    }
    var usesNativeRelay = false
    private(set) var nativeCheckpointSequence: UInt64?
    private(set) var nativeController: NativeTerminalWire.Controller?
    @ObservationIgnored private var nextNativeRecovery: ContinuousClock.Instant? = .now

    func presentNativeCheckpoint(_ bytes: Data, sequence: UInt64, generation: UUID) {
        checkpoint = bytes
        self.sequence = sequence
        self.generation = generation
        nativeCheckpointSequence = sequence
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        checkpointRevision += 1
        isAwaitingCheckpoint = true
        restoreFailure = nil
        clearControl()
    }

    func finishNativeCheckpoint(ownClient: UUID, now: ContinuousClock.Instant = .now) {
        isAwaitingCheckpoint = false
        if nextNativeRecovery == nil {
            // A checkpoint that repeatedly falls behind immediately after import needs an explicit retry.
            nextNativeRecovery = now.advanced(by: .seconds(5))
        }
        if let nativeController { applyNativeControl(nativeController, ownClient: ownClient) }
    }

    func beginNativeCheckpointAcknowledgment(revision: Int) -> UInt64? {
        guard checkpointRevision == revision, let sequence = nativeCheckpointSequence else { return nil }
        nativeCheckpointSequence = nil
        return sequence
    }

    private var nativeControlRequested = false

    func beginNativeControlRequest(take: Bool) {
        nativeControlRequested = take
        if !take { ownsControl = false }
        beginUserControlRequest()
    }

    func nativeControlWasDenied() {
        nativeControlRequested = false
        ownsControl = false
        heldInput.drop()
    }

    func applyNativeControl(_ controller: NativeTerminalWire.Controller, ownClient: UUID, rejected: Bool = false) {
        if rejected { nativeControlWasDenied() }
        nativeController = controller
        controllerConnectionID = controller.owner
        holdsLease = controller.owner == ownClient && controller.ownerConnected
        ownsControl = (!usesNativeRelay || nativeControlRequested) && !isAwaitingCheckpoint && holdsLease
        isControlRequestPending = false
    }

    @discardableResult
    func suspendNativeForCheckpoint(now: ContinuousClock.Instant = .now) -> Bool {
        nativeCheckpointSequence = nil
        isAwaitingCheckpoint = true
        restoreFailure = nil
        ownsControl = false
        isControlRequestPending = false
        // A second gap before the replacement checkpoint is acknowledged needs an explicit retry.
        let ready = nextNativeRecovery
        nextNativeRecovery = nil
        return ready.map { now >= $0 } ?? false
    }

    func appendNativeOutput(_ bytes: Data) throws {
        try appendNativeUpdate(.output(bytes), cost: bytes.count + MemoryLayout<RenderUpdate>.stride)
    }

    func appendNativeGeometry(columns: Int, rows: Int) throws {
        guard (2...1_000).contains(columns), (1...1_000).contains(rows), columns * rows <= 262_144 else {
            throw RemoteError.invalidMessage
        }
        try appendNativeUpdate(.geometry(columns: columns, rows: rows), cost: MemoryLayout<RenderUpdate>.stride)
    }

    private func appendNativeUpdate(_ update: RenderUpdate, cost: Int) throws {
        guard sequence < UInt64.max, cost <= Self.maximumBufferedOutputBytes - bufferedOutputBytes else {
            throw RemoteError.terminalOutputBehind
        }
        sequence += 1
        renderUpdates.append(update)
        bufferedOutputBytes += cost
        outputRevision += 1
    }

    var checkpoint: Data?
    var checkpointRevision = 0
    static let maximumBufferedOutputBytes = 4 * 1_024 * 1_024
    private(set) var renderUpdates: [RenderUpdate] = []
    private(set) var bufferedOutputBytes = 0
    var outputRevision = 0
    var generation: UUID?
    var sequence: UInt64 = 0
    var leaseID: UUID?
    var controllerConnectionID: UUID?
    /// Whether the Mac's last word was that this device holds the lease. Kept across a buffer
    /// resync so control comes back with the checkpoint instead of being lost.
    private(set) var holdsLease = false
    var controlExpiresAt: Date?
    var ownsControl = false
    private(set) var isControlRequestPending = false
    var activity: String?
    var fontSize: CGFloat = 13
    /// Take control automatically: keys typed on this view-only terminal while its takeover is in flight.
    @ObservationIgnored private(set) var heldInput = HeldInput<Data>()
    /// The key bar's sticky ctrl. The terminal view applies it to the next typed key, then clears it.
    var controlModifier = false
    /// The live terminal view, while one is on screen. The key bar types through it so that
    /// keys follow the emulator's current modes.
    @ObservationIgnored weak var keyInput: TerminalView?
    private(set) var isAwaitingCheckpoint = true
    /// Why this terminal is not showing anything, when the answer is not "a checkpoint is on its
    /// way". Set when the Mac reports an attach it cannot complete, or when a restore runs out of
    /// time. The pane shows this instead of a progress message, because nothing is in flight.
    private(set) var restoreFailure: String?
    var authoritativeColumns = 80
    var authoritativeRows = 24
    var gridRevision = 0

    init(route: TerminalRoute) { self.route = route }

    private var failedCompactionRevision: Int?

    var needsOutputCompaction: Bool {
        bufferedOutputBytes >= 1_024 * 1_024 && !isAwaitingCheckpoint
            && failedCompactionRevision != checkpointRevision
    }

    func recordCompactionFailure() {
        failedCompactionRevision = checkpointRevision
    }

    @discardableResult
    func compactRenderedOutput(checkpoint: Data, sequence: UInt64, revision: Int) -> Bool {
        guard !isAwaitingCheckpoint, self.sequence == sequence, checkpointRevision == revision else { return false }
        self.checkpoint = checkpoint
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        checkpointRevision += 1
        return true
    }

    func nativeConnectionInterrupted() {
        nativeControlRequested = false
        nativeCheckpointSequence = nil
        nativeController = nil
        isAwaitingCheckpoint = true
        clearControl()
    }

    func prepareForReattachment() {
        nextNativeRecovery = .now
        restoreFailure = nil
        nativeConnectionInterrupted()
    }

    func recordRestoreFailure(_ reason: String) {
        restoreFailure = reason
    }

    func clearRestoreFailure() {
        restoreFailure = nil
    }

    func apply(checkpoint: AssembledCheckpoint) {
        restoreFailure = nil
        self.checkpoint = checkpoint.bytes
        generation = checkpoint.identity.generation
        sequence = checkpoint.identity.sequence
        isAwaitingCheckpoint = false
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        checkpointRevision += 1
        // The buffer is current again, so a lease this device still holds becomes usable without
        // the user having to ask for control a second time. A lease whose deadline passed while the
        // checkpoint was in flight is gone: the Mac has taken it back and would reject the input.
        if holdsLease, controlExpiresAt.map({ $0 > .now }) == true {
            ownsControl = true
        } else if holdsLease {
            clearControl()
        }
    }

    @discardableResult
    func append(output: OutputParameters) -> Bool {
        guard !isAwaitingCheckpoint, generation == output.generation,
              sequence < UInt64.max,
              output.sequence == sequence + 1,
              output.bytes.count <= Self.maximumBufferedOutputBytes - bufferedOutputBytes else {
            return false
        }
        sequence = output.sequence
        renderUpdates.append(.output(output.bytes))
        bufferedOutputBytes += output.bytes.count
        outputRevision += 1
        return true
    }

    @discardableResult
    func invalidateForCheckpoint() -> Bool {
        guard !isAwaitingCheckpoint else { return false }
        isAwaitingCheckpoint = true
        checkpoint = nil
        generation = nil
        renderUpdates.removeAll()
        bufferedOutputBytes = 0
        outputRevision += 1
        // Input is suspended while the buffer is stale, but the lease is not given up. Dropping it
        // here meant one missed output chunk took control away for good, and a full-screen program
        // redrawing after a resize produces exactly such a gap, so control could not be held at all.
        ownsControl = false
        isControlRequestPending = false
        heldInput.drop()
        return true
    }

    @discardableResult
    func apply(control: ControlStateParameters, ownConnectionID: UUID?) -> Bool {
        if let generation, !isAwaitingCheckpoint, generation != control.generation {
            return false
        }
        generation = control.generation
        controllerConnectionID = control.controllerConnectionID
        leaseID = control.leaseID
        controlExpiresAt = control.expiresAt
        holdsLease = control.controllerConnectionID == ownConnectionID && control.leaseID != nil
        ownsControl = !isAwaitingCheckpoint && holdsLease
        isControlRequestPending = false
        if authoritativeColumns != control.columns || authoritativeRows != control.rows {
            authoritativeColumns = control.columns
            authoritativeRows = control.rows
            gridRevision += 1
        }
        return true
    }

    /// - Parameter supersedesHeldInput: an explicit Take control, Take over or Release. Keys held
    ///   for an earlier automatic request are dropped, because their deadline belongs to that request.
    func beginUserControlRequest(requestID: UUID? = nil, supersedesHeldInput: Bool = false) {
        isControlRequestPending = true
        controlRequestSerial &+= 1
        pendingControlRequestID = requestID
        if supersedesHeldInput { heldInput.drop() }
    }

    /// The relay request ID of the control request in flight, so a denial ends only that request.
    @ObservationIgnored private(set) var pendingControlRequestID: UUID?

    /// Counts control requests, so a timeout acts only on the request it was started for.
    @ObservationIgnored private(set) var controlRequestSerial = 0

    /// The request `serial` got no grant in time: stop waiting, and drop the keys held for it.
    /// A control update that does not answer the request can clear the pending flag first, so
    /// only the serial and a grant decide.
    func expireControlRequest(serial: Int) {
        guard serial == controlRequestSerial, usesNativeRelay ? isControlRequestPending : !ownsControl else { return }
        if usesNativeRelay { nativeControlWasDenied() }
        isControlRequestPending = false
        heldInput.drop()
    }

    /// Take control automatically: whether a terminal this device just opened asks for control.
    var takesControlOnView: Bool {
        !ownsControl && !isControlRequestPending && !isAwaitingCheckpoint && restoreFailure == nil
    }

    func controlRequestFailed() {
        isControlRequestPending = false
        pendingControlRequestID = nil
        heldInput.drop()
    }

    /// The Mac denied the request `requestID`. A denial of any other request changes nothing here.
    func controlRequestFailed(requestID: UUID) {
        guard requestID == pendingControlRequestID else { return }
        controlRequestFailed()
    }

    enum TypedInputOutcome: Equatable {
        /// This device has control: send these bytes, which include any input held for the takeover.
        case send(Data)
        /// The first key on a view-only terminal: ask for control. The key waits for the answer.
        case requestControl(attempt: Int)
        case held
        case dropped
    }

    /// Take control automatically. A key typed while another device has control is held, and the
    /// first one asks for control. Nothing typed here reaches the terminal before the Mac accepts.
    func receiveTypedInput(_ data: Data, asksForControl: Bool = true) -> TypedInputOutcome {
        if ownsControl, !isAwaitingCheckpoint {
            return .send(heldInput.release().reduce(into: Data()) { $0.append($1) } + data)
        }
        guard !isAwaitingCheckpoint, restoreFailure == nil else { return .dropped }
        guard asksForControl || heldInput.isHolding else { return .dropped }
        switch heldInput.hold(data) {
        case .requestControl: return .requestControl(attempt: heldInput.attempt)
        case .held: return .held
        case .dropped: return .dropped
        }
    }

    /// The held input, once, after the Mac accepted the takeover.
    func releaseAcceptedInput() -> Data? {
        guard heldInput.isHolding, ownsControl, !isAwaitingCheckpoint else { return nil }
        return heldInput.release().reduce(into: Data()) { $0.append($1) }
    }

    func dropHeldInput(attempt: Int) {
        heldInput.drop(attempt: attempt)
    }

    func hasRenewableControl(connectionID: UUID, leaseID: UUID,
                             generation: UUID, now: Date = .now) -> Bool {
        ownsControl && controllerConnectionID == connectionID
            && self.leaseID == leaseID && self.generation == generation
            && controlExpiresAt.map { $0 > now } == true && !isAwaitingCheckpoint
    }

    func clearControl() {
        leaseID = nil
        controllerConnectionID = nil
        controlExpiresAt = nil
        holdsLease = false
        ownsControl = false
        isControlRequestPending = false
        heldInput.drop()
    }
}

/// Converts a selected photo into a format the Mac's image-paste protocol accepts.
enum CompanionImagePreparation {
    static func prepareForUpload(_ data: Data) async throws -> (data: Data, contentType: RemoteTerminalImageType) {
        try Task.checkCancellation()
        let worker = Task.detached { try prepare(data) }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }

    static func prepare(_ data: Data) throws -> (data: Data, contentType: RemoteTerminalImageType) {
        try Task.checkCancellation()
        guard !data.isEmpty, data.count <= 32 * 1_024 * 1_024 else {
            throw RemoteError.messageTooLarge
        }
        if data.count <= RemoteImageChunkPayload.maximumTotalBytes,
           data.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) {
            return (data, .png)
        } else if data.count <= RemoteImageChunkPayload.maximumTotalBytes,
                  data.starts(with: [0xff, 0xd8, 0xff]) {
            return (data, .jpeg)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData,
                [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw unreadableImage()
        }
        for maximumPixels in [4096, 3072, 2048, 1024] {
            try Task.checkCancellation()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumPixels
            ] as CFDictionary) else { throw unreadableImage() }
            let photo = UIImage(cgImage: image)
            switch image.alphaInfo {
            case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
                // PNG retains transparency instead of letting JPEG turn clear pixels black.
                if let png = photo.pngData(), png.count <= RemoteImageChunkPayload.maximumTotalBytes {
                    return (png, .png)
                }
            default:
                for quality in [0.9, 0.7, 0.5] {
                    try Task.checkCancellation()
                    if let jpeg = photo.jpegData(compressionQuality: quality),
                       jpeg.count <= RemoteImageChunkPayload.maximumTotalBytes {
                        return (jpeg, .jpeg)
                    }
                }
            }
        }
        throw unreadableImage()
    }

    private static func unreadableImage() -> NSError {
        NSError(domain: "MyTermImagePaste", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "This image could not be prepared for upload. Choose another photo."])
    }
}

/// Background time from UIKit for the connection's grace period. iOS ends an app that keeps the
/// time past its expiry, so the expiry handler gives it back itself, after the scene starts its
/// teardown.
@MainActor
final class UIKitBackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    static func begin(_ expired: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let time = UIKitBackgroundTime()
        time.identifier = UIApplication.shared.beginBackgroundTask(withName: "Keep the terminal connected") {
            MainActor.assumeIsolated {
                expired()
                time.end()
            }
        }
        return { time.end() }
    }

    private func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
