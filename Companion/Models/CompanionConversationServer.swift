import Foundation
import MyTermCore
import MyTermRemote
import MyTermUI
import Observation
import UIKit

struct ConversationRoute: Hashable, Sendable {
    let serverID: String
    /// nil for a conversation that has not been started yet.
    let conversationID: String?
    var baseFolder: String
    /// Tells one new conversation from the next, even in the same folder.
    var draftID: UUID? = nil
    /// The tab that shows the conversation and keys its pane state and draft.
    var tabID: UUID? = nil
    var workspaceID: UUID? = nil
    var groupID: UUID? = nil
    /// The choice saved on a tab that has no conversation yet.
    var agent: ConversationAgent? = nil
    var folder: String? = nil
    var id: String {
        if let tabID { return "\(serverID)|tab:\(tabID.uuidString)" }
        return "\(serverID)|\(conversationID ?? "new:\(draftID?.uuidString ?? "")")"
    }

    static func new(serverID: String, baseFolder: String) -> ConversationRoute {
        ConversationRoute(serverID: serverID, conversationID: nil, baseFolder: baseFolder, draftID: UUID())
    }
}

/// Text a person had typed and not sent when its server's conversations were closed, kept so that
/// coming back to the server brings it back.
@MainActor
final class ConversationDrafts {
    struct Draft {
        var text: String
        var picks: ConversationPicks
        var baseFolder: String
        var attachments: [ConversationAttachedImage] = []
    }

    private struct Key: Hashable {
        let serverID: String
        /// nil for the new conversation.
        let conversationID: String?
        let tabID: UUID?
    }

    private var drafts: [Key: Draft] = [:]

    func keep(_ draft: Draft, serverID: String, conversationID: String?, tabID: UUID? = nil) {
        drafts[key(serverID, conversationID, tabID)] = draft
    }

    func draft(serverID: String, conversationID: String?, tabID: UUID? = nil) -> Draft? {
        drafts[key(serverID, conversationID, tabID)]
    }

    func take(serverID: String, conversationID: String?, tabID: UUID? = nil) -> Draft? {
        drafts.removeValue(forKey: key(serverID, conversationID, tabID))
    }

    /// A tab keeps its draft whatever it gets bound to.
    private func key(_ serverID: String, _ conversationID: String?, _ tabID: UUID?) -> Key {
        Key(serverID: serverID, conversationID: tabID == nil ? conversationID : nil, tabID: tabID)
    }
}

/// The conversations of one MyTerm server: the session that follows them and the pane state of those that have been opened.
@MainActor
@Observable
final class CompanionConversationServer {
    static let settingKey = "usesConversations"
    /// On until someone turns it off. Every server runs conversations, so starting from off would
    /// leave no visible way to start one.
    static let settingDefault = true
    /// This device's own choice.
    static let unifiedSkillTriggerKey = "usesUnifiedSkillTrigger"
    static let readingWidthKey = "usesConversationReadingWidth"
    static let needsUpdateMessage = "This server needs updating"

    enum Availability: Equatable {
        case checking
        case available
        case needsUpdate
        case unreachable
    }

    let serverID: String
    let name: String
    private(set) var availability = Availability.checking
    private(set) var session: ConversationSession?
    /// Also carries the server's terminal once conversations are on this connection.
    private(set) var link: RelayServerLink?
    /// What Retry, suspend, resume and close act on, whichever route the conversations take.
    @ObservationIgnored var channel: (any ConversationLink)?
    /// The page to show in the app's browser.
    var presentedPage: PresentedPage?
    var openProblem: String?
    /// Set while a conversation's project picker is asking for a folder elsewhere on the server.
    private(set) var isPickingFolder = false
    /// The pane whose picker, page or problem is on screen, so only it presents them.
    private(set) var presentingModel: ObjectIdentifier?
    /// Goes up when a tab's pane state is replaced, so the view asks for the new one.
    private var modelRevision = 0
    /// Called each time the server answers on a new connection.
    @ObservationIgnored var onConnected: (@MainActor () -> Void)?
    /// Binds the tab that started a conversation, and shows existing ones in tabs.
    @ObservationIgnored var conversationCreated: (@MainActor (ConversationRoute, ConversationSummary, String?) -> Void)?
    @ObservationIgnored var openExisting: (@MainActor (ConversationRoute, ConversationSummary) -> Void)?

    struct PresentedPage: Identifiable {
        let url: URL
        var id: String { url.absoluteString }
    }

    @ObservationIgnored private var models: [String: ConversationViewModel] = [:]
    @ObservationIgnored private var modelRoutes: [ObjectIdentifier: ConversationRoute] = [:]
    /// What each conversation tab showed in the latest layout.
    @ObservationIgnored private var tabRoutes: [ConversationRoute] = []
    @ObservationIgnored private var tabsAwaitingBind: Set<UUID> = []
    /// How many views are showing each pane state.
    @ObservationIgnored private var shown: [ObjectIdentifier: Int] = [:]
    @ObservationIgnored private var listRequest = 0
    /// The one new conversation being written, kept until it is sent or its text is cleared.
    @ObservationIgnored private var newConversation: (route: ConversationRoute, model: ConversationViewModel)?
    @ObservationIgnored private let drafts: ConversationDrafts
    @ObservationIgnored private var settingChanges: Task<Void, Never>?
    private var listState = ListStatus.connecting
    @ObservationIgnored private var closed = false
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var folderChoice: CheckedContinuation<String?, Never>?

    init(serverID: String, name: String, drafts: ConversationDrafts = ConversationDrafts()) {
        self.drafts = drafts
        self.serverID = serverID
        self.name = name
        let changes = NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification)
            .map { _ in () }
        settingChanges = Task { [weak self] in
            for await _ in changes {
                self?.applySettings()
            }
        }
    }

    deinit {
        settingChanges?.cancel()
    }

    /// Settings can change while conversations are open, so they are pushed to the ones kept.
    private func applySettings() {
        for model in models.values {
            Self.applySettings(to: model)
        }
    }

    private static func applySettings(to model: ConversationViewModel) {
        let unified = UserDefaults.standard.bool(forKey: unifiedSkillTriggerKey)
        if model.unifiedSkillTrigger != unified { model.unifiedSkillTrigger = unified }
        let reading = UserDefaults.standard.bool(forKey: readingWidthKey)
        if model.usesReadingWidth != reading { model.usesReadingWidth = reading }
    }

    static var clientInfo: ConversationClientInfo {
        ConversationClientInfo(name: UIDevice.current.name,
                               kind: UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone)
    }

    var conversations: [ConversationSummary] {
        (session?.conversations ?? []).filter { !$0.archived }
    }

    /// The line under the list when the server holds more conversations than it sent.
    var olderConversationsNotice: String? {
        session?.conversationsTruncated == true ? ConversationWording.olderConversationsNotShown : nil
    }

    /// Whether an agent is stopped until the person answers. A finished turn waiting for the next
    /// message is not that.
    var isWaitingForPerson: Bool {
        conversations.contains { $0.state.needsPerson }
    }

    enum ListStatus: Equatable {
        case live
        case connecting
        case reconnecting
        case failed(String)
    }

    /// Whether the listed conversations are current. A greeted server is not enough: the list
    /// itself has to have arrived.
    var listStatus: ListStatus {
        switch session?.connection {
        case .ready: listState
        case .connecting, nil: .connecting
        case .disconnected: .reconnecting
        case .failed(let message): .failed(message)
        }
    }

    /// Asks for the list again, or starts the connection over when there is none to ask on.
    func retryList() async {
        if case .ready = session?.connection {
            await refreshList()
        } else {
            await reconnect()
        }
    }

    private func refreshList() async {
        guard let session else { return }
        listRequest += 1
        let request = listRequest
        listState = .connecting
        do {
            try await session.list()
            guard request == listRequest else { return }
            listState = .live
        } catch {
            guard request == listRequest else { return }
            listState = .failed(error.localizedDescription)
        }
    }

    /// The session says when it is greeted, not whether its list followed, so this asks each time.
    private func followConnection() {
        guard let session, !closed else { return }
        let connection = withObservationTracking {
            session.connection
        } onChange: { [weak self] in
            Task { @MainActor in self?.followConnection() }
        }
        if case .ready = connection {
            Task {
                await refreshList()
                onConnected?()
            }
        } else {
            listRequest += 1
            listState = .connecting
        }
    }

    /// Starts the connection over, for a conversation channel that failed.
    func reconnect() async {
        await channel?.reset()
    }

    /// Folders conversations on this server were started from, most recent first. They are
    /// offered for a new one; none is chosen for the person.
    var usedBaseFolders: [String] {
        var seen: Set<String> = []
        return conversations.sorted { $0.updatedAt > $1.updatedAt }
            .map(\.baseFolder)
            .filter { seen.insert($0).inserted }
    }

    /// Follows the conversations over `link`, which also carries this server's requests.
    func start(link: RelayServerLink) async {
        guard session == nil, !closed else {
            await link.close()
            return
        }
        self.link = link
        channel = link
        if suspended { await link.suspend() }
        await follow(RelayConversationTransport(link: link))
        await link.startConversations()
    }

    /// Follows the server behind `transport`.
    func follow(_ transport: any ConversationTransport) async {
        let session = ConversationSession(transport: transport, client: Self.clientInfo)
        self.session = session
        availability = .available
        session.start()
        followConnection()
        do {
            // Before the hello this only records the wish; the session asks once it has connected.
            try await session.watchList(true)
        } catch ConversationSessionError.notConnected {
        } catch {
            await DiagnosticsLog.shared.record(category: "conversation", "list failed",
                                               detail: error.localizedDescription)
        }
    }

    /// What a tap on an address or file from a conversation can do on this device.
    enum Opening: Equatable {
        /// A web page this device can load by itself.
        case web
        /// Only the server can render it: its own loopback pages, and files a browser shows.
        case serverPage
        /// A file that would have to be copied here to be opened.
        case serverFile
        case unsupported

        init(_ url: URL, isReachable: Bool) {
            switch url.scheme?.lowercased() {
            case "http", "https": self = isReachable ? .web : .serverPage
            // The server's own patterns are not sent to clients, so the defaults stand in.
            case "file": self = TerminalPreferences().matchesBrowserFile(url) ? .serverPage : .serverFile
            default: self = .unsupported
            }
        }

        /// A page this device could load by address alone may still be one only the server can find,
        /// such as a name on its private network.
        static func placed(_ url: URL, isReachable: Bool,
                           resolve: RemoteNameResolver = RemoteNames.system) async -> Opening {
            let opening = Opening(url, isReachable: isReachable)
            guard opening == .web, let host = url.host(percentEncoded: false),
                  await RemoteLoopback.placement(of: host, resolve: resolve) == .server else { return opening }
            return .serverPage
        }

        var problem: String? {
            self == .unsupported ? "That link can't be opened on this device." : nil
        }
    }

    /// Something only the server has, which the app opens on the conversation's behalf.
    struct ServerTarget: Equatable {
        let url: URL
        let route: ConversationRoute
    }
    var serverTarget: ServerTarget?
    /// How a link's host name is looked up, to tell whose network it is on.
    @ObservationIgnored var resolveNames: RemoteNameResolver = RemoteNames.system
    /// Where this server's conversations put and read images.
    @ObservationIgnored var imageFiles: ConversationImageFiles?

    /// The pane state for a conversation, kept while this server is selected.
    func model(for route: ConversationRoute) -> ConversationViewModel? {
        _ = modelRevision
        if let model = models[route.id] { return model }
        guard let session else { return nil }
        let isNew = route.conversationID == nil && route.tabID == nil
        let saved = drafts.take(serverID: serverID, conversationID: route.conversationID, tabID: route.tabID)
        let model = makeModel(for: route, session: session,
                              picks: saved?.picks ?? ConversationPicks(
                                  agent: route.agent, project: route.folder == route.baseFolder ? nil : route.folder))
        model.draft = saved?.text ?? ""
        model.restoreAttachments(saved?.attachments ?? [])
        models[route.id] = model
        if isNew {
            let replaced = newConversation
            newConversation = (route, model)
            if let replaced {
                // Nothing leads back to it, so a message it is holding can no longer be answered. A
                // created one is reached from the list, and shutting it down would stop it sending.
                if replaced.model.conversationID == nil, shown[ObjectIdentifier(replaced.model)] == nil {
                    replaced.model.shutDown()
                }
                releaseIfDone(replaced.model)
            }
        }
        return model
    }

    private func makeModel(for route: ConversationRoute, session: ConversationSession,
                           picks: ConversationPicks) -> ConversationViewModel {
        let opener = PageOpener(server: self)
        let model = ConversationViewModel(
            session: session, conversationID: route.conversationID, baseFolder: route.baseFolder,
            serverName: name,
            picks: picks,
            openURL: { url, _ in opener.open(url) },
            pickFolderElsewhere: { await opener.server?.pickFolder(for: opener.model) })
        opener.canOpen = model.canOpen
        model.opensOnServer = { Opening($0, isReachable: false) == .serverPage }
        opener.model = ObjectIdentifier(model)
        // Without this the file rows are disabled and give no reason.
        model.openFile = { [weak self] path in
            self?.presentingModel = opener.model
            self?.openOnServer(URL(fileURLWithPath: path), from: opener.model)
        }
        model.imageFiles = imageFiles
        model.onConversationCreated = { [weak self, weak model] summary, replacing in
            guard let self, let model else { return }
            if let current = modelRoutes[ObjectIdentifier(model)], current.tabID != nil {
                conversationCreated?(current, summary, replacing)
                return
            }
            let created = ConversationRoute(serverID: serverID, conversationID: summary.id,
                                            baseFolder: summary.baseFolder)
            models[created.id] = model
        }
        if route.tabID != nil, openExisting != nil {
            model.onOpenExisting = { [weak self, weak model] summary in
                guard let self, let model, let current = modelRoutes[ObjectIdentifier(model)] else { return }
                openExisting?(current, summary)
            }
        }
        modelRoutes[ObjectIdentifier(model)] = route
        Self.applySettings(to: model)
        return model
    }

    /// A tab's binding can change under a pane that already has it open. `awaiting` names the tabs
    /// this device is still binding itself, whose panes are ahead of the layout.
    func follow(tabs: [ConversationRoute], awaiting: Set<UUID>) {
        tabRoutes = tabs
        tabsAwaitingBind = awaiting
        for route in tabs {
            guard let tabID = route.tabID, let model = models[route.id] else { continue }
            guard let bound = route.conversationID, model.conversationID != bound else {
                modelRoutes[ObjectIdentifier(model)] = route
                continue
            }
            guard !awaiting.contains(tabID), let session else { continue }
            if model.isSending {
                // Replaced once the send settles, which can put the text back.
                withObservationTracking {
                    _ = model.isSending
                } onChange: { [weak self] in
                    Task { @MainActor in
                        guard let self, !self.closed else { return }
                        self.follow(tabs: self.tabRoutes, awaiting: self.tabsAwaitingBind)
                    }
                }
                continue
            }
            let replacement = makeModel(for: route, session: session, picks: model.picks)
            replacement.draft = model.draft
            model.draft = ""
            models[route.id] = replacement
            releaseIfDone(model)
            modelRevision += 1
        }
    }

    /// Another tab showed a tab's conversation in another tab, so its pane state goes with it.
    func move(from origin: ConversationRoute, to destination: ConversationRoute) {
        guard origin.id != destination.id, let model = models[origin.id],
              model.conversationID == destination.conversationID else { return }
        let displaced = models[destination.id]
        models[origin.id] = nil
        models[destination.id] = model
        modelRoutes[ObjectIdentifier(model)] = destination
        modelRevision += 1
        if let displaced, displaced !== model { handOver(displaced, to: destination) }
    }

    /// Gives what was typed in a replaced pane to the one now showing its conversation.
    private func handOver(_ displaced: ConversationViewModel, to route: ConversationRoute) {
        if displaced.isSending {
            // Looked at again when the send settles, which can put the text back.
            withObservationTracking {
                _ = displaced.isSending
            } onChange: { [weak self] in
                Task { @MainActor in self?.handOver(displaced, to: route) }
            }
            return
        }
        if !displaced.draft.isEmpty, let model = models[route.id], model !== displaced {
            model.draft = model.draft.isEmpty ? displaced.draft : "\(displaced.draft)\n\(model.draft)"
            displaced.draft = ""
        }
        releaseIfDone(displaced)
    }

    /// The new conversation still being written, for the sidebar's entry to reopen. nil when there
    /// is none, and a fresh one can be started.
    func resumedNewConversation() -> ConversationRoute? {
        if let newConversation {
            // Once it has been created it is reached from the list, and this entry starts another.
            if newConversation.model.conversationID == nil, holdsUnsentWork(newConversation.model) {
                models[newConversation.route.id] = newConversation.model
                return newConversation.route
            }
            self.newConversation = nil
            releaseIfDone(newConversation.model)
        }
        guard let saved = drafts.draft(serverID: serverID, conversationID: nil) else { return nil }
        return .new(serverID: serverID, baseFolder: saved.baseFolder)
    }

    /// Typed text, or a message still on its way that may yet come back.
    private func holdsUnsentWork(_ model: ConversationViewModel) -> Bool {
        !model.draft.isEmpty || model.isSending
    }

    func appeared(_ model: ConversationViewModel, for route: ConversationRoute) {
        shown[ObjectIdentifier(model), default: 0] += 1
        model.isHidden = false
        models[route.id] = model
    }

    /// Lets go of a conversation nothing is showing, unless it holds unsent work.
    func disappeared(_ model: ConversationViewModel, for route: ConversationRoute) {
        let key = ObjectIdentifier(model)
        shown[key, default: 1] -= 1
        guard shown[key, default: 0] <= 0 else { return }
        shown[key] = nil
        model.isHidden = true
        releaseIfDone(model)
    }

    /// A first message still on its way must not start a conversation that no tab shows.
    func tabClosed(_ tabID: UUID) {
        for model in models.values
        where model.isSending && modelRoutes[ObjectIdentifier(model)]?.tabID == tabID {
            model.tabClosed()
        }
    }

    private func releaseIfDone(_ model: ConversationViewModel) {
        guard !closed, shown[ObjectIdentifier(model)] == nil else { return }
        if model.isSending {
            // Looked at again when the send settles, which can put the text back.
            withObservationTracking {
                _ = model.isSending
            } onChange: { [weak self, weak model] in
                Task { @MainActor in
                    guard let self, let model else { return }
                    self.releaseIfDone(model)
                }
            }
            return
        }
        guard model.draft.isEmpty, !holdsUnsentAnswers(model) else { return }
        if newConversation?.model === model { newConversation = nil }
        models = models.filter { $0.value !== model }
        modelRoutes[ObjectIdentifier(model)] = nil
        model.shutDown()
        guard let conversation = model.conversationID, let session else { return }
        Task {
            // Opened again in the meantime, it stays followed.
            guard !models.values.contains(where: { $0.conversationID == conversation }) else { return }
            await session.close(conversation)
        }
    }

    /// Choices, words or notes for a question that is still waiting and has not been sent.
    private func holdsUnsentAnswers(_ model: ConversationViewModel) -> Bool {
        model.entries.contains {
            guard case .prompt(let entry) = $0, entry.isOpen else { return false }
            return model.hasAnswer(entry.request)
                || model.promptNotes[entry.request.prompt]?.values.contains { !$0.isEmpty } == true
        }
    }

    /// Keeps what was typed for the next time this server is selected. A send cut off by closing
    /// gets to put its text back first.
    private func keepDrafts() async {
        for _ in 0..<100 where models.values.contains(where: { $0.isSending }) {
            await Task.yield()
        }
        // Two new conversations share one saved draft, so the one still being written goes last.
        let last = newConversation?.model
        let ordered = models.values.filter { $0 !== last } + [last].compactMap(\.self)
        for model in ordered where !model.draft.isEmpty {
            drafts.keep(ConversationDrafts.Draft(text: model.draft, picks: model.picks, baseFolder: model.baseFolder,
                                                 attachments: model.heldAttachments),
                        serverID: serverID, conversationID: model.conversationID,
                        tabID: modelRoutes[ObjectIdentifier(model)]?.tabID)
        }
    }

    /// How many pane states are being kept.
    var retainedModelCount: Int { Set(models.values.map(ObjectIdentifier.init)).count }

    private func pickFolder(for model: ObjectIdentifier?) async -> String? {
        finishPickingFolder(nil)
        guard !closed else { return nil }
        presentingModel = model
        return await withCheckedContinuation { continuation in
            folderChoice = continuation
            isPickingFolder = true
        }
    }

    /// Answers the picker; nil when the person backed out. Safe to call more than once.
    func finishPickingFolder(_ path: String?) {
        isPickingFolder = false
        folderChoice?.resume(returning: path)
        folderChoice = nil
    }

    /// The app has left the screen: nothing connects, or keeps checking, until `resume`.
    func suspend() async {
        suspended = true
        await channel?.suspend()
    }

    func resume() async {
        suspended = false
        await channel?.resume()
    }

    func close() async {
        closed = true
        settingChanges?.cancel()
        finishPickingFolder(nil)
        // A held message waits on the person, and stopping the session does not end that send.
        for model in models.values { model.shutDown() }
        session?.stop()
        await keepDrafts()
        newConversation = nil
        models = [:]
        modelRoutes = [:]
        shown = [:]
        await channel?.close()
        channel = nil
        link = nil
    }

    private func openOnServer(_ url: URL, from model: ObjectIdentifier?) {
        guard let model, let route = modelRoutes[model] else { return }
        serverTarget = ServerTarget(url: url, route: route)
    }

    @MainActor
    private final class PageOpener {
        weak var server: CompanionConversationServer?
        var canOpen: (@MainActor (URL) -> Bool)?
        var model: ObjectIdentifier?

        init(server: CompanionConversationServer) { self.server = server }

        func open(_ url: URL) {
            guard let server else { return }
            let model = model
            server.presentingModel = model
            let isReachable = canOpen?(url) == true
            Task {
                switch await Opening.placed(url, isReachable: isReachable, resolve: server.resolveNames) {
                case .web: server.presentedPage = PresentedPage(url: url)
                case .serverPage, .serverFile: server.openOnServer(url, from: model)
                case .unsupported: server.openProblem = Opening.unsupported.problem
                }
            }
        }
    }
}
