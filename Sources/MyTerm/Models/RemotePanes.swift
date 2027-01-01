import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import OSLog
import Observation

/// The other servers of the account and the panes showing their sessions.
@MainActor
@Observable
final class RemotePanes {
    struct Server {
        var channel: @MainActor (_ session: UUID) -> any RemoteTerminalChannel
        var clientID: UUID
        var launch: (AccountLaunchRequest) async throws -> UUID
        var stop: (UUID) async throws -> Void
        /// Everything else the server offers. nil only where a test stands in for it.
        var client: AccountServerClient? = nil
        /// What the server says about each of its sessions.
        var sessions: () async throws -> [AccountSession] = { [] }
        var conversations: (@MainActor () -> RemoteConversationLink)? = nil
    }

    typealias Connect = @MainActor (AccountLayout.Server) throws -> Server

    private(set) var servers: [AccountLayout.Server] = []
    private(set) var localServerID: String?
    private(set) var panes: [TabID: RemoteTerminalSession] = [:]
    /// Terminal connections held to one server. It takes sixteen from a device and keeps four of
    /// them for single requests (lists, files, uploads). Of the other twelve this uses six, which
    /// leaves room for the conversation, the announcement watcher and browser tabs. A pane over
    /// this takes the connection of the hidden one shown longest ago, and any pane without one
    /// follows its session through the server's list.
    static let attachedPerServer = 6
    @ObservationIgnored private var targets: [TabID: (serverID: String, session: UUID)] = [:]
    @ObservationIgnored private var listing: Task<Void, Never>?
    @ObservationIgnored var listingInterval = Duration.seconds(3)
    @ObservationIgnored var listingLimit = Duration.seconds(10)
    @ObservationIgnored private var asking: [String: Task<Void, Never>] = [:]
    /// When each pane was last seen on screen, by a count rather than a clock.
    @ObservationIgnored private var shown: [TabID: Int] = [:]
    @ObservationIgnored private var showings = 0
    /// Sessions that closing a tab ended. Reopening one needs a new shell.
    @ObservationIgnored private var ended: Set<UUID> = []
    @ObservationIgnored private var makeServer: Connect?
    @ObservationIgnored private var connected: [String: Server] = [:]
    @ObservationIgnored private var closing: (() async -> Void)?

    var otherServers: [AccountLayout.Server] { servers.filter { $0.id != localServerID } }

    func name(of serverID: String) -> String {
        servers.first { $0.id == serverID }?.name ?? rememberedNames[serverID] ?? "another server"
    }

    /// A tab of this Mac showing what the opener made of a server's file.
    struct CopyTab: Codable, Equatable {
        var serverID: String
        var host: String?
        var port: Int?
    }

    /// Stands as the origin of an opener's requests, so that the tab it opens is known for a copy.
    @ObservationIgnored var copyOrigins: [TabID: String] = [:]
    private var copyTabs: [TabID: CopyTab] = [:]
    @ObservationIgnored var copyTabsFile: URL? {
        didSet {
            guard let copyTabsFile, let data = try? Data(contentsOf: copyTabsFile),
                  let saved = try? JSONDecoder().decode([TabID: CopyTab].self, from: data) else { return }
            copyTabs = saved.merging(copyTabs) { _, current in current }
        }
    }

    func markCopy(_ tabID: TabID, of serverID: String, showing url: URL) {
        copyTabs[tabID] = CopyTab(serverID: serverID, host: url.host(), port: url.port)
        save(copyTabs, to: copyTabsFile, what: "Which tabs are copies")
    }

    /// The server whose file the tab still shows a copy of; a tab that has since gone elsewhere is not one.
    func copiedFrom(_ tab: Tab) -> String? {
        guard let copy = copyTabs[tab.id], let url = tab.browserSession?.url,
              url.host() == copy.host, url.port == copy.port else { return nil }
        return copy.serverID
    }

    private func save(_ value: some Encodable, to file: URL?, what: String) {
        guard let file else { return }
        do {
            try JSONEncoder().encode(value).write(to: file, options: .atomic)
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "account-workspaces")
                .notice("\(what, privacy: .public) was not saved: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Where the names of servers seen are kept, so a pane of one since removed still says which.
    @ObservationIgnored var namesFile: URL? {
        didSet {
            guard let namesFile, let data = try? Data(contentsOf: namesFile),
                  let saved = try? JSONDecoder().decode([String: String].self, from: data) else { return }
            rememberedNames = saved.merging(rememberedNames) { _, current in current }
        }
    }
    private var rememberedNames: [String: String] = [:]

    /// The layout's record of servers taken off the account, which a Mac that never saw one needs.
    static func removedNames(in layout: AccountLayout) -> [String: String] {
        guard case .array(let removed)? = layout.unknownFields.values["removedServers"] else { return [:] }
        var names: [String: String] = [:]
        for case .object(let server) in removed {
            guard case .string(let id)? = server["id"], case .string(let name)? = server["name"] else { continue }
            names[id] = name
        }
        return names
    }

    private func remember(_ servers: [AccountLayout.Server], removedNames: [String: String]) {
        var names = rememberedNames.merging(removedNames) { _, removed in removed }
        for server in servers { names[server.id] = server.name }
        guard names != rememberedNames else { return }
        rememberedNames = names
        save(names, to: namesFile, what: "Server names")
    }

    func connect(localServerID: String, makeServer: @escaping Connect, closing: @escaping () async -> Void) {
        for pane in panes.values { pane.disconnect() }
        if let previous = self.closing { Task { await previous() } }
        connected = [:]
        self.localServerID = localServerID
        self.makeServer = makeServer
        self.closing = closing
        attachWaiting()
    }

    /// Lets go of every server. The panes stay and wait, for the next `connect` to attach them.
    func disconnect() {
        for pane in panes.values { pane.disconnect() }
        if let closing { Task { await closing() } }
        closing = nil
        makeServer = nil
        connected = [:]
        for request in asking.values { request.cancel() }
        asking = [:]
    }

    /// `removedNames` are of servers the account no longer lists, for the panes still pointing at them.
    func update(servers: [AccountLayout.Server], removedNames: [String: String] = [:]) {
        remember(servers, removedNames: removedNames)
        guard servers != self.servers else { return }
        self.servers = servers
        connected = [:]
        attachWaiting()
    }

    func server(_ serverID: String) throws -> Server {
        if let held = connected[serverID] { return held }
        guard let makeServer, let target = servers.first(where: { $0.id == serverID }) else {
            throw RemoteError.offline
        }
        let made = try makeServer(target)
        connected[serverID] = made
        return made
    }

    /// Follows a tab's session on its server, attaching now or as soon as the server is known.
    func add(_ pane: RemoteTerminalSession, tabID: TabID, serverID: String, session: UUID) {
        release(tabID)
        panes[tabID] = pane
        targets[tabID] = (serverID, session)
        pane.onNeedsLink = { [weak self] in self?.attach(tabID) }
        pane.onVisibilityChanged = { [weak self] in
            guard let self else { return }
            showings += 1
            shown[tabID] = showings
        }
        if linked(to: serverID).count < Self.attachedPerServer { attach(tabID) }
        startListing()
    }

    func attach(_ tabID: TabID) {
        guard let pane = panes[tabID], pane.wantsLink, let target = targets[tabID] else { return }
        do {
            let server = try server(target.serverID)
            makeRoom(on: target.serverID)
            let session = target.session
            let client = server.client
            pane.connect(RemoteTerminalLink(channel: server.channel(session), clientID: server.clientID) { data in
                guard let client else { throw RemoteError.offline }
                return try await client.uploadImage(data, session: session)
            })
        } catch {
            pane.connectionFailed(error.localizedDescription)
        }
    }

    private func linked(to serverID: String) -> [TabID] {
        targets.filter { $0.value.serverID == serverID && panes[$0.key]?.isLinked == true }.map(\.key)
    }

    /// Panes on screen are never taken from, so more of those than the limit all stay attached.
    private func makeRoom(on serverID: String) {
        var held = linked(to: serverID)
        while held.count >= Self.attachedPerServer {
            let oldest = held.filter { panes[$0]?.isOnScreen == false }
                .min { (shown[$0] ?? 0) < (shown[$1] ?? 0) }
            guard let oldest else { return }
            panes[oldest]?.yieldConnection()
            held.removeAll { $0 == oldest }
        }
    }

    /// Panes on screen first, then the others while there is room.
    private func attachWaiting() {
        guard makeServer != nil else { return }
        let waiting = panes.keys.sorted {
            let first = panes[$0]?.isOnScreen == true, second = panes[$1]?.isOnScreen == true
            return first == second ? $0.rawValue.uuidString < $1.rawValue.uuidString : first
        }
        for tabID in waiting {
            guard let serverID = targets[tabID]?.serverID, servers.contains(where: { $0.id == serverID }),
                  panes[tabID]?.isOnScreen == true || linked(to: serverID).count < Self.attachedPerServer
            else { continue }
            attach(tabID)
        }
    }

    func release(_ tabID: TabID) {
        targets[tabID] = nil
        shown[tabID] = nil
        panes.removeValue(forKey: tabID)?.detach()
        if panes.isEmpty {
            listing?.cancel()
            listing = nil
            for request in asking.values { request.cancel() }
            asking = [:]
        }
    }

    private func startListing() {
        guard listing == nil else { return }
        listing = Task { [weak self] in
            while !Task.isCancelled {
                self?.readListings()
                guard let interval = self?.listingInterval else { return }
                do { try await Task.sleep(for: interval) }
                catch { return }
            }
        }
    }

    /// One request per server, for titles, folders and what agents are doing in every pane. Each
    /// server is asked on its own, so that one that does not answer holds up no other.
    func readListings() {
        for serverID in Set(targets.values.map(\.serverID)) where asking[serverID] == nil
            && servers.contains(where: { $0.id == serverID }) {
            asking[serverID] = Task { [weak self] in
                await self?.readListing(of: serverID)
                self?.asking[serverID] = nil
            }
        }
    }

    private func readListing(of serverID: String) async {
        do {
            let listed = try await sessions(of: server(serverID))
            let sessions = Dictionary(listed.compactMap { session in
                UUID(uuidString: session.id).map { ($0, session) }
            }, uniquingKeysWith: { first, _ in first })
            for (tabID, target) in targets where target.serverID == serverID {
                guard let pane = panes[tabID] else { continue }
                if let session = sessions[target.session] { pane.apply(listing: session) }
                // A pane that found the server away is still waiting; nothing else would try again.
                if pane.isOnScreen { attach(tabID) } else { pane.serverReachable() }
            }
        } catch {
            guard !Task.isCancelled else { return }
            // Attached panes learn this from their own connection; the others say it here.
            for (tabID, target) in targets where target.serverID == serverID {
                panes[tabID]?.connectionFailed(error.localizedDescription)
            }
        }
    }

    /// The server's list, or `timedOut`, whether or not the request itself ever returns.
    private func sessions(of server: Server) async throws -> [AccountSession] {
        let (answers, answer) = AsyncStream<Result<[AccountSession], Error>>.makeStream()
        let request = Task {
            do { answer.yield(.success(try await server.sessions())) }
            catch { answer.yield(.failure(error)) }
        }
        let limit = listingLimit
        let timer = Task {
            do { try await Task.sleep(for: limit) }
            catch { return }
            answer.yield(.failure(RemoteError.timedOut))
        }
        defer {
            request.cancel()
            timer.cancel()
        }
        for await first in answers { return try first.get() }
        throw CancellationError()
    }

    func launch(on serverID: String, directory: String? = nil, history: String? = nil) async throws -> UUID {
        try await server(serverID).launch(AccountLaunchRequest(directory: directory, history: history))
    }

    func stop(session: UUID, on serverID: String) async throws {
        // Said before the request, so a tab reopened while it is on its way does not attach to a
        // shell that is about to go.
        ended.insert(session)
        do {
            try await server(serverID).stop(session)
        } catch {
            ended.remove(session)
            throw error
        }
    }

    func hasEnded(_ session: UUID) -> Bool { ended.contains(session) }
}
