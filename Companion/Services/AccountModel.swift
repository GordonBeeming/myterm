import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import MyTermBrowserSync
import MyTermUI
import Observation

/// What the app asks of one server, apart from the streams that need the real client.
protocol AccountServing: Sendable {
    func sessions() async throws -> [AccountSession]
    func launch(_ request: AccountLaunchRequest) async throws -> UUID
    func stop(session: UUID) async throws
}

extension AccountServerClient: AccountServing {}

enum ServerState: Equatable, Sendable {
    case unknown
    case online
    case offline(String)
    /// Reachable, but too old for account features.
    case needsUpdate

    var title: String {
        switch self {
        case .unknown: "Checking"
        case .online: "Online"
        case .offline: "Can't reach it right now, retrying"
        case .needsUpdate: "Needs an update"
        }
    }
}

enum AccountModelError: Error, LocalizedError, Equatable {
    case unknownServer
    case notConnected
    /// The person is signing out or switching, so a change made now would be lost.
    case beingLeft
    /// The new session could not be added to the workspaces, and could not be stopped either.
    case orphanedSession(server: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .unknownServer: "That server is no longer part of this account."
        case .notConnected: "This device is not connected to the account."
        case .beingLeft: "This device is leaving the account. Cancel that before changing workspaces."
        case .orphanedSession(let server, let reason):
            "The terminal started on \(server) but could not be added to the workspace or stopped: \(reason)"
        }
    }
}

/// The account's layout key in the keychain. An older key never replaces a newer one.
struct LayoutKeyStore: Sendable {
    let secrets: any SecretStore
    let accountID: UUID

    var storageKey: String { "account-layout-key-\(accountID.uuidString.lowercased())" }

    func load() throws -> AccountLayoutKey? {
        guard let data = try secrets.read(account: storageKey) else { return nil }
        return try JSONDecoder().decode(AccountLayoutKey.self, from: data)
    }

    func save(_ key: AccountLayoutKey) throws {
        if let existing = try load(), existing.generation > key.generation { return }
        try secrets.write(try JSONEncoder().encode(key), account: storageKey)
    }

    func delete() throws { try secrets.delete(account: storageKey) }
}

/// The signed-in account: the one set of workspaces and the servers its tabs run on. There is one
/// per app, so every window shares one relay socket.
@MainActor
@Observable
final class AccountModel {
    struct Live: Sendable {
        let store: AccountLayoutStore
        let connection: AccountRelayConnection
        let endpointKey: CloudflareRelayEndpointKey
        let keys: LayoutKeyStore
        let anchor: String
        let relay: RelayEndpoint
    }

    static let sessionPollInterval = Duration.seconds(4)
    static let offlinePollInterval = Duration.seconds(8)

    let accountID: UUID
    let relayOrigin: String
    /// The name the relay is known by, shown in Settings.
    var displayName: String { URL(string: relayOrigin)?.host ?? relayOrigin }

    private(set) var layout: AccountLayout?
    private(set) var projection: RemoteWorkspaceProjection?
    private(set) var status: AccountLayoutStore.Status = .loading
    /// A problem with work this model does on its own, for the screen to show.
    var errorMessage: String?
    private(set) var sessions: [String: [AccountSession]] = [:]
    private(set) var serverStates: [String: ServerState] = [:]
    /// The server that approved this device. It is the only one known before the first layout.
    private(set) var approvingServer: AccountLayout.Server?

    @ObservationIgnored private let live: Live?
    let browserSignIns: BrowserSignIns?
    /// Stand-ins for the relay, used by fixtures and tests.
    @ObservationIgnored var editOverride: ((@Sendable (inout AccountLayout) throws -> Void) async throws -> Void)?
    @ObservationIgnored var serverOverride: ((String) -> (any AccountServing)?)?
    @ObservationIgnored var saveOverride: (() async -> Bool)?

    /// Sessions this phone started since it opened. The server leaves them under this phone's
    /// control, so their first view must be able to type without asking for it.
    @ObservationIgnored private var launchedSessions: Set<UUID> = []
    /// What tabs closed here ran that still has to be stopped. Saved, so that quitting before the
    /// removal reaches the account does not leave a shell or an agent running that no tab shows.
    struct PendingStop: Codable, Hashable {
        let serverID: String
        /// A terminal's session, or nil for a conversation.
        var sessionID: UUID?
        var conversationID: String?

        init?(_ tab: AccountLayout.Tab) {
            serverID = tab.serverID
            switch tab.kind {
            case .terminal: sessionID = tab.sessionID?.accountUUID
            case .conversation: conversationID = tab.conversation.flatMap { $0.id.isEmpty ? nil : $0.id }
            default: break
            }
            if sessionID == nil, conversationID == nil { return nil }
        }

        func isShown(in tab: AccountLayout.Tab) -> Bool {
            PendingStop(tab) == self
        }
    }

    @ObservationIgnored private var pendingStops: [PendingStop] = []
    @ObservationIgnored private var editHolds = 0
    @ObservationIgnored private let pendingStopsFile: URL?
    @ObservationIgnored private var isStoppingSessions = false
    @ObservationIgnored private var stopsAgain = false
    @ObservationIgnored private var clients: [String: (signingKey: String, client: AccountServerClient)] = [:]
    @ObservationIgnored private var watchers: [String: [Task<Void, Never>]] = [:]
    @ObservationIgnored private var storeTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var keyFetch: Task<Void, Never>?
    @ObservationIgnored private var activeScenes: Set<UUID> = []
    @ObservationIgnored private var announcedRevision: Int64 = 0
    @ObservationIgnored private var conversations: [String: CompanionConversationServer] = [:]
    @ObservationIgnored private var conversationStarts: [String: Task<Void, Never>] = [:]
    /// What each conversation is doing, by server and conversation.
    @ObservationIgnored private var summaries: [String: [String: ConversationSummary]] = [:]
    @ObservationIgnored private var summaryWatch = 0
    @ObservationIgnored let conversationDrafts = ConversationDrafts()

    init(accountID: UUID, relayOrigin: String, approvingServer: AccountLayout.Server? = nil, live: Live? = nil,
         pendingStopsFile: URL? = nil) {
        self.pendingStopsFile = pendingStopsFile
        self.accountID = accountID
        self.relayOrigin = relayOrigin
        self.approvingServer = approvingServer
        self.live = live
        browserSignIns = live.map {
            BrowserSignIns(anchor: $0.anchor, accountID: accountID, clientID: $0.endpointKey.endpointID, relay: $0.relay)
        }
        loadPendingStops()
    }

    // MARK: What the account holds

    var servers: [AccountLayout.Server] {
        var values = layout?.servers ?? []
        if let approvingServer, !values.contains(where: { $0.id == approvingServer.id }) {
            values.append(approvingServer)
        }
        return values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func server(_ id: String) -> AccountLayout.Server? { servers.first { $0.id == id } }

    func serverName(_ id: String) -> String { server(id)?.name ?? "Unknown server" }

    /// The name to put on a pane, only when there is more than one server to tell apart.
    func paneServerLabel(_ id: String?) -> String? {
        guard let id, servers.count > 1 else { return nil }
        return serverName(id)
    }

    func serverID(forTab tabID: UUID) -> String? { layout?.tab(tabID)?.serverID }

    func state(of serverID: String) -> ServerState { serverStates[serverID] ?? .unknown }

    func connectionID(forServer serverID: String) -> ServerConnectionID {
        ServerConnectionID(relayOrigin: relayOrigin, accountID: accountID, serverID: serverID)
    }

    /// Whether a session is still running on its server, as last heard.
    func isRunning(sessionID: String, on serverID: String) -> Bool {
        sessions[serverID]?.first { $0.id.accountUUID == sessionID.accountUUID }?.running == true
    }

    /// What the agent in a terminal tab lost the last time the server brought it back, and why it
    /// would not come back after the next restart or move, as the server reports them. nil when
    /// there is nothing to say, or no agent.
    func agentResumeNote(forTab tabID: UUID) -> String? {
        guard let tab = layout?.tab(tabID), let sessionID = tab.sessionID,
              let session = sessions[tab.serverID]?
                .first(where: { $0.id.accountUUID == sessionID.accountUUID }) else { return nil }
        let sentences = session.agentLosses.map(Self.agentLossSentence)
            + [session.agentResume.flatMap(Self.agentResumeSentence)].compactMap { $0 }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    static func agentLossSentence(_ loss: AccountSession.AgentLoss) -> String {
        switch loss {
        case .permissionMode: "This agent came back asking for approvals again."
        case .pluginMissing: "This agent came back without a plugin, because the plugin's folder is gone."
        case .launchOptions: "This agent came back without some of the options it was started with."
        }
    }

    static func agentResumeSentence(_ code: String) -> String? {
        switch code {
        case "ready": nil
        case "permissionMode":
            "This agent keeps working. It skips some approvals, so it stays on the older version, and after "
                + "a server restart it asks for approval again."
        case "pluginMissing":
            "A plugin folder this agent started with is gone, so it won't be moved. After a server restart "
                + "it comes back without that plugin."
        case "launchOptions":
            "This agent started with an option MyTerm can't repeat, so it won't be moved, and a server "
                + "restart may lose it or the option."
        case "profile":
            "This agent won't come back by itself: it uses a sign-in folder MyTerm can't name."
        case "incomplete":
            "This agent won't come back by itself: it hasn't said which conversation it's in, or its "
                + "folder is gone."
        case "turnedOff": "The Mac app is set not to bring agents back in this pane."
        case "noReport":
            "This agent won't come back by itself: the server has no report from its status hooks."
        default: "This agent may not come back by itself after a restart or an update."
        }
    }

    /// True only when the server said the session is over. No answer yet is not a no.
    func hasStopped(sessionID: String, on serverID: String) -> Bool {
        switch state(of: serverID) {
        case .offline, .needsUpdate: return false
        case .unknown, .online: break
        }
        return sessions[serverID]?.first { $0.id.accountUUID == sessionID.accountUUID }?.running == false
    }

    /// Takes a new copy of the layout, from the store or a fixture.
    func apply(layout: AccountLayout) {
        guard layout != self.layout else { return }
        self.layout = layout
        // Without a store behind it, a layout handed in is all there is to wait for.
        if live == nil { status = .synced }
        rebuildProjection()
        reconcileWatchers()
        followConversationTabs()
    }

    func apply(sessions values: [AccountSession], for serverID: String) {
        guard sessions[serverID] != values else { return }
        sessions[serverID] = values
        rebuildProjection()
    }

    func apply(state: ServerState, for serverID: String) {
        guard serverStates[serverID] != state else { return }
        serverStates[serverID] = state
        if state == .online, status == .synced { Task { await stopClosedSessions() } }
        Task {
            await DiagnosticsLog.shared.record(category: "server", state.title.lowercased(),
                                               detail: "server=\(serverID.prefix(8))")
        }
    }

    private func rebuildProjection() {
        guard let layout else {
            projection = nil
            return
        }
        let next = AccountProjection.build(layout, sessions: sessions, conversations: summaries)
        if next != projection { projection = next }
    }

    /// Keeps the conversation tabs saying what their conversations are doing. Each call replaces the
    /// watch before it, so there is only ever one.
    private func followSummaries() {
        summaryWatch += 1
        let watch = summaryWatch
        let held = conversations
        summaries = withObservationTracking {
            held.mapValues { server in
                Dictionary(server.conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.summaryWatch == watch else { return }
                self.followSummaries()
            }
        }
        rebuildProjection()
    }

    // MARK: Lifecycle

    func start() {
        guard let live, storeTasks.isEmpty else { return }
        let store = live.store
        storeTasks = [
            Task { [weak self] in
                for await layout in await store.updates {
                    self?.apply(layout: layout)
                }
            },
            Task { [weak self] in
                for await status in await store.statusUpdates {
                    await self?.apply(status: status)
                }
            },
            Task {
                for await state in await live.connection.states {
                    let name = switch state {
                    case .idle: "idle"
                    case .connecting: "connecting"
                    case .connected: "connected"
                    case .offline: "offline"
                    case .signedOut: "signed out"
                    }
                    switch state {
                    case .connected: DeviceNetworkMonitor.shared.relayAnswered()
                    case .offline: DeviceNetworkMonitor.shared.connectionWentDown()
                    case .idle, .connecting, .signedOut: break
                    }
                    await DiagnosticsLog.shared.record(category: "relay", name)
                }
            },
            Task { [weak self] in
                do { try await store.refresh() }
                catch {
                    await DiagnosticsLog.shared.record(category: "layout", "first load failed",
                                                       detail: error.localizedDescription)
                }
                self?.fetchLayoutKeyIfNeeded()
            },
        ]
        reconcileWatchers()
    }

    private func apply(status: AccountLayoutStore.Status) async {
        guard status != self.status else { return }
        self.status = status
        let name: String = switch status {
        case .loading: "loading"
        case .empty: "empty"
        case .synced: "synced"
        case .offline: "offline"
        case .needsKey(let generation): "needs key generation=\(generation)"
        case .readOnly: "read only"
        case .undecryptable: "undecryptable"
        case .signedOut: "signed out"
        case .failed: "failed"
        }
        await DiagnosticsLog.shared.record(category: "layout", name)
        if status == .synced {
            await announceRevision()
            await stopClosedSessions()
        }
        fetchLayoutKeyIfNeeded()
    }

    /// Scenes come and go; the account stays connected while any of them is on screen.
    func setActive(_ active: Bool, scene: UUID) async {
        let wasActive = !activeScenes.isEmpty
        if active { activeScenes.insert(scene) } else { activeScenes.remove(scene) }
        let isActive = !activeScenes.isEmpty
        guard wasActive != isActive else { return }
        await live?.connection.setActive(isActive)
        await live?.store.setActive(isActive)
        if isActive {
            reconcileWatchers()
            for server in conversations.values { await server.resume() }
        } else {
            stopWatchers()
            for server in conversations.values { await server.suspend() }
        }
    }

    func close() async {
        for task in storeTasks { task.cancel() }
        storeTasks = []
        keyFetch?.cancel()
        keyFetch = nil
        stopWatchers()
        for task in conversationStarts.values { task.cancel() }
        conversationStarts = [:]
        let openConversations = conversations.values
        conversations = [:]
        summaryWatch += 1
        for server in openConversations { await server.close() }
        clients = [:]
        await live?.store.close()
        await live?.connection.close()
    }

    // MARK: Layout changes

    /// Refuses changes while the account is being left. They are checked for once, before the sign-out
    /// or the other sign-in, so one made in another window after that would be lost without a word.
    func holdEdits() { editHolds += 1 }
    func releaseEdits() { editHolds = max(0, editHolds - 1) }

    func edit(_ change: @escaping @Sendable (inout AccountLayout) throws -> Void) async throws {
        guard editHolds == 0 else { throw AccountModelError.beingLeft }
        if let editOverride {
            try await editOverride(change)
            return
        }
        guard let store = live?.store else {
            guard var copy = layout else { throw AccountModelError.notConnected }
            try change(&copy)
            apply(layout: copy)
            return
        }
        try await store.edit(change)
        if let current = await store.current { apply(layout: current) }
        await announceRevision()
    }

    /// Sends waiting changes and takes in what other devices saved. False when that did not work.
    private func saveLayout() async -> Bool {
        if let saveOverride { return await saveOverride() }
        guard let store = live?.store else { return true }
        do {
            try await store.refresh()
        } catch {
            await DiagnosticsLog.shared.record(category: "layout", "save failed",
                                               detail: error.localizedDescription)
            return false
        }
        if let current = await store.current { apply(layout: current) }
        await announceRevision()
        return true
    }

    /// Sends waiting changes and stops the sessions of closed tabs. True when any of that is still
    /// to be done, so leaving the account now would lose it.
    func sendUnsentChanges() async -> Bool {
        let saved = await saveLayout()
        if saved { await stopClosedSessions() }
        var unsent = !saved
        if let store = live?.store { unsent = await store.hasUnsentEdits }
        return unsent || !pendingStops.isEmpty
    }

    /// Notes the sessions of tabs about to be closed, before the removal can be saved anywhere.
    func willClose(_ tabs: [AccountLayout.Tab]) {
        let added = tabs.compactMap(PendingStop.init).filter { !pendingStops.contains($0) }
        guard !added.isEmpty else { return }
        pendingStops += added
        savePendingStops()
    }

    /// Stops the sessions of closed tabs once the saved workspaces no longer have them. Another
    /// device that moved or renamed a tab meanwhile keeps it, and its session keeps running.
    func finishClosing(_ tabs: [AccountLayout.Tab]) async {
        willClose(tabs)
        // One that names its conversation already is ended with the other stops, unless it is shown elsewhere.
        for tab in tabs where tab.kind == .conversation && PendingStop(tab) == nil {
            conversations[tab.serverID]?.tabClosed(tab.id.accountUUID)
        }
        if await saveLayout() { await stopClosedSessions() }
    }

    private func stopClosedSessions() async {
        guard !pendingStops.isEmpty else { return }
        // A server that answers while another's stop is awaited is looked at once that is done.
        guard !isStoppingSessions else {
            stopsAgain = true
            return
        }
        isStoppingSessions = true
        defer { isStoppingSessions = false }
        repeat {
            stopsAgain = false
            await stopClosedSessionsOnce()
        } while stopsAgain && !pendingStops.isEmpty
    }

    private func stopClosedSessionsOnce() async {
        if let store = live?.store {
            guard await !store.hasUnsentEdits else { return }
            if let current = await store.current { apply(layout: current) }
        }
        for stop in pendingStops {
            // Looked at again for each one: the layout can change while the one before was stopping.
            guard let layout else { return }
            let isUsed = layout.workspaces.flatMap(\.groups).flatMap(\.tabs)
                .contains(where: stop.isShown(in:))
            if !isUsed {
                guard await hasStoppedNow(stop) else { continue }
            }
            pendingStops.removeAll { $0 == stop }
            savePendingStops()
        }
    }

    /// Stops the session. True when the server did, or says it has already gone.
    private func hasStoppedNow(_ stop: PendingStop) async -> Bool {
        if let conversation = stop.conversationID { return await hasEnded(conversation, on: stop.serverID) }
        guard let server = serving(stop.serverID), let sessionID = stop.sessionID else { return false }
        do {
            try await server.stop(session: sessionID)
            return true
        } catch {
            do {
                let running = try await server.sessions()
                    .contains { $0.id.accountUUID == sessionID && $0.running }
                if !running { return true }
                errorMessage = "A closed tab's session on \(serverName(stop.serverID)) could not be stopped: "
                    + "\(error.localizedDescription) MyTerm will try again."
            } catch {
                // The server cannot be asked. It is tried again when it is back.
                await DiagnosticsLog.shared.record(category: "layout", "stop waiting for server",
                                                   detail: error.localizedDescription)
            }
            return false
        }
    }

    /// Ends the conversation's agent. True when the server did, or has no such conversation.
    private func hasEnded(_ conversation: String, on serverID: String) async -> Bool {
        guard let session = conversationServer(serverID)?.session else { return false }
        do {
            try await session.end(conversation)
            return true
        } catch ConversationSessionError.server(.notFound, _) {
            return true
        } catch ConversationSessionError.server(_, let message) {
            errorMessage = "A closed conversation's agent on \(serverName(serverID)) could not be stopped: "
                + "\(message) MyTerm will try again."
        } catch {
            // The server cannot be asked. It is tried again when it is back.
            await DiagnosticsLog.shared.record(category: "layout", "end waiting for server",
                                               detail: error.localizedDescription)
        }
        return false
    }

    private func loadPendingStops() {
        guard let file = pendingStopsFile, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            pendingStops = try JSONDecoder().decode([PendingStop].self, from: Data(contentsOf: file))
        } catch {
            errorMessage = "The list of closed sessions still to be stopped could not be read: "
                + error.localizedDescription
        }
    }

    private func savePendingStops() {
        guard let file = pendingStopsFile else { return }
        do {
            try JSONEncoder().encode(pendingStops).write(to: file, options: .atomic)
        } catch {
            errorMessage = "A closed session may keep running if MyTerm quits now: \(error.localizedDescription)"
        }
    }

    /// Tells the servers, so their other clients read the new copy without waiting.
    private func announceRevision() async {
        guard let store = live?.store else { return }
        let revision = await store.revision
        guard revision > announcedRevision else { return }
        announcedRevision = revision
        for server in servers where state(of: server.id) == .online {
            guard let client = client(for: server.id) else { continue }
            Task {
                do { try await client.layoutChanged(revision: revision) }
                catch {
                    await DiagnosticsLog.shared.record(category: "layout", "announce failed",
                                                       detail: error.localizedDescription)
                }
            }
        }
    }

    // MARK: Servers

    /// True once for a session this phone started, so a later release of control stays released.
    func claimLaunched(_ session: UUID) -> Bool { launchedSessions.remove(session) != nil }

    func client(for serverID: String) -> AccountServerClient? {
        guard let live, let server = server(serverID) else { return nil }
        if let existing = clients[serverID], existing.signingKey == server.signingKey { return existing.client }
        do {
            let client = try AccountServerClient(connection: live.connection, server: server,
                                                 endpointKey: live.endpointKey)
            clients[serverID] = (server.signingKey, client)
            return client
        } catch {
            apply(state: .offline(error.localizedDescription), for: serverID)
            return nil
        }
    }

    func allowMobileBrowserSharing(workspaceID: UUID) async throws {
        try await edit { layout in
            try layout.updateWorkspace(workspaceID) { $0.mobileBrowserFallback = true }
        }
    }

    func serving(_ serverID: String) -> (any AccountServing)? {
        serverOverride?(serverID) ?? client(for: serverID)
    }

    /// Starts the session first, so a tab never names a session that does not exist. If the tab
    /// cannot be added the session is stopped again.
    func launchTerminal(on serverID: String, request: AccountLaunchRequest,
                        adding add: @escaping @Sendable (inout AccountLayout, UUID) throws -> Void) async throws -> UUID {
        guard let server = serving(serverID) else { throw AccountModelError.unknownServer }
        let session = try await server.launch(request)
        launchedSessions.insert(session)
        do {
            try await edit { try add(&$0, session) }
        } catch {
            do { try await server.stop(session: session) }
            catch let stopError {
                throw AccountModelError.orphanedSession(server: serverName(serverID),
                                                        reason: stopError.localizedDescription)
            }
            throw error
        }
        return session
    }

    private func reconcileWatchers() {
        guard live != nil, !activeScenes.isEmpty else { return }
        let wanted = Set(servers.map(\.id))
        for id in watchers.keys where !wanted.contains(id) {
            watchers.removeValue(forKey: id)?.forEach { $0.cancel() }
        }
        for id in wanted where watchers[id] == nil {
            guard let client = client(for: id) else { continue }
            watchers[id] = [
                Task { [weak self] in
                    while !Task.isCancelled {
                        var delay = Self.sessionPollInterval
                        do {
                            guard try await client.isSupported() else {
                                self?.apply(state: .needsUpdate, for: id)
                                try await Task.sleep(for: Self.offlinePollInterval)
                                continue
                            }
                            let values = try await client.sessions()
                            guard !Task.isCancelled else { return }
                            let reconnected = self?.state(of: id) != .online
                            self?.apply(sessions: values, for: id)
                            self?.apply(state: .online, for: id)
                            // The key may have been rotated while this server was out of reach.
                            if reconnected { await self?.takeLayoutKey(from: client, serverID: id) }
                            self?.fetchLayoutKeyIfNeeded()
                        } catch {
                            guard !Task.isCancelled else { return }
                            self?.apply(state: .offline(error.localizedDescription), for: id)
                            delay = Self.offlinePollInterval
                        }
                        do { try await Task.sleep(for: delay) }
                        catch { return }
                    }
                },
                Task { [weak self] in
                    for await revision in await client.layoutChanges() {
                        await self?.live?.store.remoteChanged(revision: revision)
                    }
                },
            ]
        }
    }

    private func stopWatchers() {
        for tasks in watchers.values { tasks.forEach { $0.cancel() } }
        watchers = [:]
    }

    /// Asks the servers for the layout key when this device has none, or an outdated one.
    func fetchLayoutKeyIfNeeded() {
        guard let live, keyFetch == nil else { return }
        let needed: UInt32
        if case .needsKey(let generation) = status {
            needed = generation
        } else {
            do { guard try live.keys.load() == nil else { return } }
            catch {
                Task { await DiagnosticsLog.shared.record(category: "layout", "key read failed") }
                return
            }
            needed = 0
        }
        keyFetch = Task { [weak self] in
            await self?.fetchLayoutKey(atLeast: needed)
            self?.keyFetch = nil
        }
    }

    private func fetchLayoutKey(atLeast generation: UInt32) async {
        guard let live else { return }
        for server in servers {
            guard !Task.isCancelled, let client = client(for: server.id) else { continue }
            do {
                guard let key = try await client.layoutKey(), key.generation >= generation else { continue }
                try live.keys.save(key)
                await DiagnosticsLog.shared.record(category: "layout", "key received",
                                                   detail: "generation=\(key.generation)")
                try await live.store.refresh()
                return
            } catch {
                await DiagnosticsLog.shared.record(category: "layout", "key fetch failed",
                                                   detail: error.localizedDescription)
            }
        }
    }

    private func takeLayoutKey(from client: AccountServerClient, serverID: String) async {
        guard let live else { return }
        do {
            guard let key = try await client.layoutKey() else { return }
            let held = try live.keys.load()
            guard held.map({ key.generation > $0.generation }) ?? true else { return }
            try live.keys.save(key)
            await DiagnosticsLog.shared.record(category: "layout", "key received",
                                               detail: "generation=\(key.generation)")
            try await live.store.refresh()
        } catch {
            await DiagnosticsLog.shared.record(category: "layout", "key fetch failed",
                                               detail: error.localizedDescription)
        }
    }

    /// An older generation's key, for a stored copy that was sealed before a rotation.
    func layoutKey(generation: UInt32) async -> AccountLayoutKey? {
        for server in servers {
            guard let client = client(for: server.id) else { continue }
            do {
                if let key = try await client.layoutKey(generation: generation) { return key }
            } catch {
                await DiagnosticsLog.shared.record(category: "layout", "old key fetch failed",
                                                   detail: error.localizedDescription)
            }
        }
        return nil
    }

    // MARK: Conversations

    /// One per server, kept for the life of the sign-in.
    func conversationServer(_ serverID: String) -> CompanionConversationServer? {
        if let existing = conversations[serverID] { return existing }
        guard server(serverID) != nil, client(for: serverID) != nil || serverOverride != nil else { return nil }
        let server = CompanionConversationServer(serverID: serverID, name: serverName(serverID),
                                                 drafts: conversationDrafts)
        adopt(server)
        if let client = client(for: serverID) {
            server.imageFiles = Self.imageFiles(for: client, serverID: serverID)
            conversationStarts[serverID] = Task {
                let link = await client.conversations()
                await server.start(link: link)
            }
        }
        return server
    }

    private static func imageFiles(for client: AccountServerClient, serverID: String) -> ConversationImageFiles {
        let cache = FileManager.default.temporaryDirectory
            .appending(path: "conversation-images/\(serverID.accountUUID.uuidString)", directoryHint: .isDirectory)
        return ConversationImageFiles(cache: cache, upload: { data, conversation, progress in
            try await client.uploadImage(data, conversation: conversation) { sent, total in
                progress(total == 0 ? 1 : Double(sent) / Double(total))
            }
        }, uploadFile: { file, name, conversation, progress in
            try await client.uploadFile(file, name: name, conversation: conversation) { sent, total in
                progress(total == 0 ? 1 : Double(sent) / Double(total))
            }
        }, load: { path in
            let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            try await ServerFileDownload.run(to: file, parts: client.fileContents(path: path))
            return try Data(contentsOf: file)
        })
    }

    func adopt(_ server: CompanionConversationServer) {
        conversations[server.serverID] = server
        server.onConnected = { [weak self] in
            guard let self, status == .synced else { return }
            Task { await self.stopClosedSessions() }
        }
        server.conversationCreated = { [weak self] route, summary, _ in
            self?.bind(conversationID: summary.id, baseFolder: summary.baseFolder, to: route)
        }
        server.openExisting = { [weak self] route, summary in
            self?.bind(conversationID: summary.id, baseFolder: summary.baseFolder, to: route)
        }
        followConversationTabs()
        followSummaries()
    }

    private func bind(conversationID: String, baseFolder: String, to route: ConversationRoute) {
        guard let tabID = route.tabID else { return }
        Task {
            do {
                try await edit { layout in
                    try layout.updateTab(tabID) { tab in
                        tab.conversation?.id = conversationID
                        tab.conversation?.baseFolder = baseFolder
                    }
                }
            } catch {
                await DiagnosticsLog.shared.record(category: "conversation", "bind failed",
                                                   detail: error.localizedDescription)
            }
        }
    }

    func conversationRoute(tabID: UUID) -> ConversationRoute? {
        guard let layout else { return nil }
        for workspace in layout.workspaces {
            for group in workspace.groups {
                guard let tab = group.tabs.first(where: { $0.id.accountUUID == tabID }),
                      tab.kind == .conversation, let conversation = tab.conversation else { continue }
                return ConversationRoute(serverID: tab.serverID,
                                         conversationID: conversation.id.isEmpty ? nil : conversation.id,
                                         baseFolder: conversation.baseFolder, tabID: tabID,
                                         workspaceID: workspace.id.accountUUID, groupID: group.id.accountUUID,
                                         agent: ConversationAgent(conversation.agent), folder: conversation.folder)
            }
        }
        return nil
    }

    private func followConversationTabs() {
        guard let layout else { return }
        let routes = layout.workspaces.flatMap(\.groups).flatMap(\.tabs)
            .compactMap { conversationRoute(tabID: $0.id.accountUUID) }
        // The inbox shows what a conversation is doing before anyone opens it.
        for serverID in Set(routes.map(\.serverID)) { _ = conversationServer(serverID) }
        for (serverID, server) in conversations {
            server.follow(tabs: routes.filter { $0.serverID == serverID }, awaiting: [])
        }
    }
}
