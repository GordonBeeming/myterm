import Foundation
import Observation

public enum ConversationSessionError: Error, Equatable, Sendable {
    case notConnected
    case disconnected
    case timedOut
    case server(ConversationErrorCode, message: String)
    case invalidReply(String)
    case messageTooLarge
}

extension ConversationSessionError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected to the MyTerm server."
        case .disconnected: "The connection to the MyTerm server dropped."
        case .timedOut: "The MyTerm server did not answer in time."
        case .server(_, let message): message
        case .invalidReply: "The MyTerm server sent something this version cannot read."
        case .messageTooLarge: "That is too long to send in one message."
        }
    }
}

public enum ConversationConnectionState: Equatable, Sendable {
    case connecting
    case ready(agents: [ConversationAgentInfo])
    case disconnected
    case failed(String)
}

/// One client's side of the conversation protocol over one connection: hello, request matching,
/// catch-up and the timelines of the conversations it has open. It never resends a message.
@MainActor
@Observable
public final class ConversationSession {
    public private(set) var connection: ConversationConnectionState = .connecting
    /// What can be used on this connection: what the server has, less what a relay route cannot carry.
    public private(set) var serverFeatures: Set<String> = []
    /// What the server calls this client in its logs. Kept while disconnected, as the messages stay.
    private var clientIDs: Set<String> = []
    public private(set) var conversations: [ConversationSummary] = []
    /// True when the last list left older conversations out.
    public private(set) var conversationsTruncated = false
    public private(set) var timelines: [String: ConversationTimeline] = [:]
    /// Why a conversation could not be caught up.
    public private(set) var subscriptionProblems: [String: String] = [:]
    /// Conversations whose transcript has caught up and is receiving live events.
    public private(set) var liveConversations: Set<String> = []
    /// Conversations whose earlier part is on its way.
    public private(set) var loadingEarlier: Set<String> = []
    /// Why the earlier part of a conversation could not be loaded.
    public private(set) var earlierProblems: [String: String] = [:]
    /// The last frame that could not be read.
    public private(set) var protocolProblem: String?

    @ObservationIgnored private let transport: any ConversationTransport
    @ObservationIgnored private let client: ConversationClientInfo
    @ObservationIgnored private let timeout: Duration
    @ObservationIgnored private let helloRetryWindow: Duration
    @ObservationIgnored private let trimDelay: Duration
    @ObservationIgnored private var assembler = ConversationPartAssembler()
    @ObservationIgnored private var pending: [String: Pending] = [:]
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var opened: Set<String> = []
    @ObservationIgnored private var syncs: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var watchingList = false
    @ObservationIgnored private var isConnected = false
    @ObservationIgnored private var connectionNumber = 0
    /// Closed conversations whose transcript is kept, oldest first.
    @ObservationIgnored private var closed: [String] = []
    /// Messages the log never took, kept when their transcript is dropped.
    @ObservationIgnored private var unlogged: [String: [ConversationTimeline.LocalMessage]] = [:]
    private static let keptClosedTimelines = 8
    /// Events on their way to a transcript, which shows them once it has them all.
    @ObservationIgnored private var gathered: [String: [ConversationSequencedEvent]] = [:]
    /// The views that show an earlier part of a conversation, which has to stay.
    @ObservationIgnored private var readers: [String: Set<UUID>] = [:]
    @ObservationIgnored private var trims: [String: Task<Void, Never>] = [:]
    /// With more events than this held, a transcript goes back to its newest part.
    private static let heldEventLimit = 3 * ConversationProtocol.latestEvents
    private static let earlierEvents = 3 * ConversationProtocol.maximumHistoryLimit
    /// Large events come few to a reply.
    private static let earlierRequests = 6
    /// Which load is under way, to tell it from one begun before the conversation was closed.
    @ObservationIgnored private var loads: [String: UUID] = [:]
    /// How many events it took to fill the view at the end, which has to stay.
    @ObservationIgnored private var needed: [String: Int] = [:]

    private struct Pending {
        /// Runs in the reader, before the next frame, so a page is applied ahead of the pushes behind it.
        let receive: @MainActor (Result<ConversationFrame, ConversationSessionError>) -> Void
        let deadline: Task<Void, Never>
        /// Tells a late failure of this attempt from a retry that reuses its id.
        let attempt: UUID
        var write: Task<Void, Never>?
    }

    public init(transport: any ConversationTransport, client: ConversationClientInfo,
                timeout: Duration = .seconds(30), helloRetryWindow: Duration = .seconds(30),
                trimDelay: Duration = .seconds(30)) {
        self.transport = transport
        self.client = client
        self.timeout = timeout
        self.helloRetryWindow = helloRetryWindow
        self.trimDelay = trimDelay
    }

    public func start() {
        guard reader == nil else { return }
        let events = transport.events
        reader = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
            self?.connectionLost()
        }
    }

    public func stop() {
        reader?.cancel()
        reader = nil
        connectionLost()
    }

    public func timeline(for conversation: String) -> ConversationTimeline {
        timelines[conversation] ?? makeTimeline(conversation)
    }

    // MARK: Conversations

    /// Starts following a conversation; it stays followed across reconnects until `close`.
    public func open(_ conversation: String) {
        opened.insert(conversation)
        closed.removeAll { $0 == conversation }
        if timelines[conversation] == nil { timelines[conversation] = makeTimeline(conversation) }
        synchronize(conversation)
    }

    /// Whether the conversation is open here, caught up or not.
    public func isFollowing(_ conversation: String) -> Bool {
        opened.contains(conversation)
    }

    public func close(_ conversation: String) async {
        opened.remove(conversation)
        liveConversations.remove(conversation)
        syncs.removeValue(forKey: conversation)?.task.cancel()
        trims.removeValue(forKey: conversation)?.cancel()
        gathered[conversation] = nil
        earlierProblems[conversation] = nil
        needed[conversation] = nil
        readers[conversation] = nil
        loads[conversation] = nil
        loadingEarlier.remove(conversation)
        retire(conversation)
        guard isReady else { return }
        do {
            _ = try await request(ConversationRequest.Unsubscribe(conversation: conversation),
                                  as: ConversationEmptyResult.self)
        } catch {
            // Pushes for a closed conversation are ignored, so a lost unsubscribe only costs traffic.
            protocolProblem = error.localizedDescription
        }
    }

    /// A closed transcript keeps its place for a quick reopen, without the tool output it fetched.
    /// Only the latest few are kept. A message the server has not logged outlives its transcript.
    private func retire(_ conversation: String) {
        timelines[conversation]?.details = [:]
        timelines[conversation]?.staleDetails = []
        closed.removeAll { $0 == conversation }
        closed.append(conversation)
        var excess = closed.count - Self.keptClosedTimelines
        // A send still waiting for its reply has to find its transcript.
        for candidate in closed where timelines[candidate]?.isSending != true {
            // A long one is as quick to get again as to keep.
            let isLong = (timelines[candidate]?.heldEvents ?? 0) > Self.heldEventLimit
            guard excess > 0 || isLong && timelines[candidate]?.hasUnsettledSend != true else { continue }
            if let messages = timelines[candidate]?.local {
                unlogged[candidate] = messages.isEmpty ? nil : messages
            }
            timelines[candidate] = nil
            subscriptionProblems[candidate] = nil
            closed.removeAll { $0 == candidate }
            excess -= 1
        }
    }

    @discardableResult
    public func list() async throws -> [ConversationSummary] {
        let result = try await request(ConversationRequest.List(), as: ConversationListResult.self) { [weak self] result in
            guard let self else { return }
            self.conversations = result.conversations
            self.conversationsTruncated = result.truncated ?? false
            for summary in result.conversations { self.timelines[summary.id]?.update(summary: summary) }
        }
        return result.conversations
    }

    /// Keeps `conversations` current, across reconnects, while on.
    public func watchList(_ on: Bool) async throws {
        watchingList = on
        _ = try await request(ConversationRequest.WatchList(on: on), as: ConversationEmptyResult.self)
        if on { try await list() }
    }

    /// Pass the same `id` to repeat a create that got no reply: the server makes one conversation.
    public func create(_ body: ConversationRequest.Create,
                       id: String = UUID().uuidString) async throws -> ConversationSummary {
        // A new worktree is set up before the server replies.
        let result = try await request(body, id: id, timeout: max(timeout, .seconds(180)),
                                       as: ConversationCreateResult.self) { [weak self] result in
            self?.upsert(result.summary)
        }
        return result.summary
    }

    public func archive(_ conversation: String) async throws {
        _ = try await request(ConversationRequest.Archive(conversation: conversation),
                              as: ConversationEmptyResult.self)
    }

    // MARK: In a conversation

    /// Sends a message. If no reply comes the message is shown as uncertain and left to the person.
    /// `id` names the send: it is the entry's `request` in the timeline, before and after the
    /// server logs it, and passing it again repeats this send rather than making another.
    /// `steer` puts it into the running turn; a server that cannot do that queues it. One that takes
    /// no images is told in the text where they are.
    public func send(_ text: String, images: [ConversationImage] = [], to conversation: String, steer: Bool = false,
                     id: String = UUID().uuidString) async throws {
        let attaches = !images.isEmpty && supports(ConversationFeature.images)
        let text = attaches || images.isEmpty
            ? text : text + "\n\n" + images.map { "[\($0.name)]: \($0.path)" }.joined(separator: "\n")
        if timelines[conversation] == nil { timelines[conversation] = makeTimeline(conversation) }
        timelines[conversation]?.addLocalMessage(id: id, text: text, images: attaches ? images : [])
        do {
            // A conversation's first send can wait on its setup script.
            let body = ConversationRequest.Send(
                conversation: conversation, text: text, images: attaches ? images : nil,
                steer: steer && supports(ConversationFeature.steer) ? true : nil)
            _ = try await request(body, id: id, timeout: max(timeout, .seconds(180)), as: ConversationSendResult.self) { [weak self] result in
                self?.timelines[conversation]?.acceptLocalMessage(id: id, messageID: result.messageId)
            }
        } catch let error as ConversationSessionError {
            let delivery: ConversationDelivery = switch error {
            case .notConnected, .messageTooLarge: .undelivered
            // A lost host leg is reported as an error after the message may have been stored.
            case .server(.internalError, _), .server(.other(_), _): .uncertain
            case .server: .undelivered
            case .disconnected, .timedOut, .invalidReply: .uncertain
            }
            timelines[conversation]?.markLocalMessage(id: id, delivery: delivery)
            throw error
        } catch {
            timelines[conversation]?.markLocalMessage(id: id, delivery: .uncertain)
            throw error
        }
    }

    /// Steers a queued message along with everything queued ahead of it.
    public func steer(through message: String, in conversation: String) async throws {
        _ = try await request(ConversationRequest.Steer(conversation: conversation, message: message),
                              as: ConversationEmptyResult.self)
    }

    public func answer(_ prompt: String, in conversation: String, decision: ConversationDecision) async throws {
        _ = try await request(
            ConversationRequest.Answer(conversation: conversation, prompt: prompt, decision: decision),
            as: ConversationEmptyResult.self)
    }

    public func interrupt(_ conversation: String) async throws {
        _ = try await request(ConversationRequest.Interrupt(conversation: conversation),
                              as: ConversationEmptyResult.self)
    }

    public func stopBackground(_ conversation: String) async throws {
        _ = try await request(ConversationRequest.Interrupt(conversation: conversation, background: true),
                              as: ConversationEmptyResult.self)
    }

    /// Stops the turn, the queue and whatever runs in the background, because the person closed the
    /// conversation. It stays as it is, and their next message starts its agent again.
    public func end(_ conversation: String) async throws {
        _ = try await request(ConversationRequest.Interrupt(conversation: conversation, end: true),
                              as: ConversationEmptyResult.self)
        // The list says who has it. One that is not in the list may be an earlier host's too, and
        // asking again does nothing where the agent has already ended.
        let summary = conversations.first { $0.id == conversation }
        let mayBeAnEarlierHosts = summary == nil || summary?.heldBy != nil
        guard !supports(ConversationFeature.end) || mayBeAnEarlierHosts,
              supports(ConversationFeature.stopBackground) else { return }
        // A host from before `end` took that for a stop of the turn alone, and it refuses to stop
        // the background work until that turn is over.
        for attempt in 1...Self.backgroundStopAttempts {
            do {
                try await stopBackground(conversation)
                return
            } catch ConversationSessionError.server where attempt < Self.backgroundStopAttempts {
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private static let backgroundStopAttempts = 10

    /// Whether ending the conversation would stop anything. Nil when that is not known, as before
    /// the server has answered or when it left the conversation out of its list.
    public func isRunning(_ conversation: String) -> Bool? {
        guard isReady else { return nil }
        if liveConversations.contains(conversation), let state = timelines[conversation]?.state {
            return state.isRunning
        }
        if let summary = conversations.first(where: { $0.id == conversation }) { return summary.state.isRunning }
        return conversations.isEmpty || conversationsTruncated ? nil : false
    }

    public func setModel(_ model: String, in conversation: String) async throws {
        _ = try await request(ConversationRequest.SetModel(conversation: conversation, model: model),
                              as: ConversationEmptyResult.self)
    }

    public func setReasoning(_ reasoning: String, in conversation: String) async throws {
        _ = try await request(ConversationRequest.SetReasoning(conversation: conversation, reasoning: reasoning),
                              as: ConversationEmptyResult.self)
    }

    public func setPermissions(_ permissions: ConversationPermissions, in conversation: String) async throws {
        _ = try await request(
            ConversationRequest.SetPermissions(conversation: conversation, permissions: permissions),
            as: ConversationEmptyResult.self)
    }

    /// Fetches what a work row hides. The outcome lands in the timeline's `details`.
    public func loadDetail(_ item: String, in conversation: String, raw: Bool) async {
        timelines[conversation]?.staleDetails.remove(item)
        // What is already shown stays until its replacement arrives.
        if case .loaded = timelines[conversation]?.details[item] {} else {
            timelines[conversation]?.details[item] = .loading
        }
        do {
            let result = try await request(
                ConversationRequest.ItemDetail(conversation: conversation, item: item, raw: raw),
                as: ConversationItemDetailResult.self)
            guard !closed.contains(conversation) else { return }
            timelines[conversation]?.details[item] = .loaded(result, raw: raw)
        } catch {
            timelines[conversation]?.details[item] = .failed(error.localizedDescription)
        }
    }

    public func options(agent: ConversationAgent? = nil, baseFolder: String, project: String? = nil,
                        starting: ConversationStartingChoices? = nil,
                        allProfiles: Bool = false) async throws -> ConversationOptionsResult {
        try await request(ConversationRequest.Options(agent: agent, baseFolder: baseFolder, project: project,
                                                      starting: starting, allProfiles: allProfiles),
                          as: ConversationOptionsResult.self)
    }

    /// Whether this device wrote it. A server reached over the account names every author, this one
    /// included, and a person's own name over their own words says nothing.
    public func isThisDevice(_ author: ConversationAuthor) -> Bool {
        // Names are not unique: two phones can both be "iPhone". An older server gives nothing better.
        if clientIDs.isEmpty { return author.name == client.name && author.kind == client.kind }
        return clientIDs.contains(author.clientId)
    }

    public func supports(_ feature: String) -> Bool {
        serverFeatures.contains(feature)
    }

    /// What can be typed after `/` or `$` in a started conversation.
    public func catalogue(conversation: String, refresh: Bool = false) async throws -> ConversationCatalogue {
        let agent = timelines[conversation]?.summary?.agent
            ?? conversations.first { $0.id == conversation }?.agent
        return try await catalogue(ConversationRequest.Catalogue(conversation: conversation, refresh: refresh),
                                   agent: agent ?? .other(""))
    }

    /// The same for a conversation that has not been sent yet.
    public func catalogue(agent: ConversationAgent, baseFolder: String, project: String? = nil,
                          profile: String? = nil, refresh: Bool = false) async throws -> ConversationCatalogue {
        try await catalogue(ConversationRequest.Catalogue(agent: agent, baseFolder: baseFolder, project: project,
                                                          profile: profile, refresh: refresh), agent: agent)
    }

    /// An older server may close the stream on a kind it does not know, so it is never asked.
    private func catalogue(_ body: ConversationRequest.Catalogue,
                           agent: ConversationAgent) async throws -> ConversationCatalogue {
        guard isReady else { throw ConversationSessionError.notConnected }
        guard supports(ConversationFeature.catalogue) else {
            return ConversationCatalogue(
                agent: agent, state: .unavailable,
                message: "This MyTerm server needs updating to list commands and skills.")
        }
        return try await request(body, as: ConversationCatalogue.self)
    }

    public func folders(in path: String, filter: String? = nil) async throws -> ConversationFoldersResult {
        try await request(ConversationRequest.Folders(path: path, filter: filter),
                          as: ConversationFoldersResult.self)
    }

    // MARK: Requests

    private var isReady: Bool {
        if case .ready = connection { true } else { false }
    }

    private func request<Body: ConversationRequestBody, Value: Codable & Sendable>(
        _ body: Body, id: String = UUID().uuidString, timeout: Duration? = nil, as type: Value.Type,
        inline: (@MainActor (Value) -> Void)? = nil
    ) async throws -> Value {
        guard isReady else { throw ConversationSessionError.notConnected }
        return try await exchange(body, id: id, timeout: timeout) { frame in
            guard frame.kind == ConversationReplyKind.ok.rawValue else {
                throw ConversationSessionError.invalidReply("reply kind \(frame.kind)")
            }
            let value = try JSONDecoder().decode(ConversationOkReply<Value>.self, from: frame.payload).result
            inline?(value)
            return value
        }
    }

    private func exchange<Body: ConversationRequestBody, Value: Sendable>(
        _ body: Body, id: String, timeout: Duration?,
        decode: @escaping @MainActor (ConversationFrame) throws -> Value
    ) async throws -> Value {
        let frame: ConversationFrame
        do {
            frame = try ConversationFrameCodec.frame(body, id: id)
        } catch ConversationFrameError.payloadTooLarge {
            throw ConversationSessionError.messageTooLarge
        }
        let limit = timeout ?? self.timeout
        let attempt = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard isConnected, pending[id] == nil, !Task.isCancelled else {
                    continuation.resume(throwing: ConversationSessionError.notConnected)
                    return
                }
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(for: limit) } catch { return }
                    self?.finish(id, .failure(.timedOut), attempt: attempt)
                }
                pending[id] = Pending(receive: { result in
                    do {
                        continuation.resume(returning: try decode(try result.get()))
                    } catch let error as ConversationSessionError {
                        continuation.resume(throwing: error)
                    } catch {
                        continuation.resume(throwing: ConversationSessionError.invalidReply("\(error)"))
                    }
                }, deadline: deadline, attempt: attempt)
                let transport = self.transport
                pending[id]?.write = Task { [weak self] in
                    do {
                        try Task.checkCancellation()
                        try await transport.send(frame)
                    } catch {
                        self?.finish(id, .failure(.disconnected), attempt: attempt)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, .failure(.disconnected), attempt: attempt) }
        }
    }

    private func finish(_ id: String, _ result: Result<ConversationFrame, ConversationSessionError>,
                        attempt: UUID? = nil) {
        guard let entry = pending[id], attempt == nil || entry.attempt == attempt else { return }
        pending[id] = nil
        entry.deadline.cancel()
        // A request given up on must not be written afterwards.
        if case .failure = result { entry.write?.cancel() }
        entry.receive(result)
    }

    // MARK: Incoming

    /// Not private so a test can deliver two frames with no suspension between them.
    func handle(_ event: ConversationTransportEvent) {
        switch event {
        case .connected:
            startOver()
        case .disconnected:
            connectionLost()
        case .frame(let frame):
            do {
                if let whole = try assembler.accept(frame) { try route(whole) }
            } catch {
                protocolProblem = "\(error)"
            }
        }
    }

    /// Fails what was in flight, then says hello; the hello resubscribes every open conversation.
    private func startOver() {
        connectionLost()
        isConnected = true
        connection = .connecting
        greet()
    }

    private func connectionLost() {
        isConnected = false
        connectionNumber += 1
        connection = .disconnected
        serverFeatures = []
        assembler = ConversationPartAssembler()
        liveConversations = []
        for sync in syncs.values { sync.task.cancel() }
        syncs = [:]
        for id in Array(pending.keys) { finish(id, .failure(.disconnected)) }
    }

    private func greet() {
        let number = connectionNumber
        let hello = ConversationRequest.Hello(client: client)
        Task { [weak self] in
            guard let self, number == self.connectionNumber else { return }
            do {
                guard let reply = try await self.sayHello(hello, connection: number) else { return }
                guard number == self.connectionNumber else { return }
                guard reply.protocol == ConversationProtocol.version else {
                    self.connection = .failed("This MyTerm server speaks a different conversation protocol.")
                    return
                }
                self.serverFeatures = self.usableFeatures(reply)
                self.clientIDs = Set(reply.clientIds)
                self.connection = .ready(agents: reply.agents)
                for conversation in self.opened { self.synchronize(conversation) }
                if self.watchingList { try await self.watchList(true) }
            } catch {
                guard number == self.connectionNumber else { return }
                if self.isReady {
                    self.protocolProblem = error.localizedDescription
                } else {
                    self.connection = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func usableFeatures(_ reply: ConversationHelloReply) -> Set<String> {
        let server = Set(reply.features)
        guard let route = reply.routeFeatures else { return transport.isRelayed ? [] : server }
        return server.intersection(route)
    }

    /// A server whose conversation host is restarting answers `unsupported`, as one too old for
    /// conversations does, so only a refusal that lasts is reported. Returns nil once there is
    /// nothing more for this connection to do.
    private func sayHello(_ hello: ConversationRequest.Hello,
                          connection number: Int) async throws -> ConversationHelloReply? {
        let clock = ContinuousClock()
        let deadline = clock.now + helloRetryWindow
        var delay = min(.milliseconds(250), helloRetryWindow / 8)
        while number == connectionNumber {
            do {
                return try await exchange(hello, id: UUID().uuidString, timeout: nil) { frame in
                    guard frame.kind == ConversationReplyKind.helloOk.rawValue else {
                        throw ConversationSessionError.invalidReply("reply kind \(frame.kind)")
                    }
                    return try JSONDecoder().decode(ConversationHelloReply.self, from: frame.payload)
                }
            } catch ConversationSessionError.server(.unsupported, _) {
                guard number == connectionNumber else { break }
                guard clock.now + delay < deadline else {
                    connection = .failed("This MyTerm server needs updating to use conversations.")
                    break
                }
                try await Task.sleep(for: delay)
                delay = min(delay * 2, .seconds(5))
            }
        }
        return nil
    }

    private func route(_ frame: ConversationFrame) throws {
        let decoder = JSONDecoder()
        switch ConversationReplyKind(rawValue: frame.kind) {
        case .helloOk, .ok:
            finish(try decoder.decode(ReplyID.self, from: frame.payload).id, .success(frame))
        case .error:
            let reply = try decoder.decode(ConversationErrorReply.self, from: frame.payload)
            if let id = reply.id, pending[id] != nil {
                finish(id, .failure(.server(reply.code, message: reply.message)))
            } else if reply.code == .busy, let conversation = reply.conversation {
                // The server stopped pushing because this client fell behind; catch up from the last event.
                guard opened.contains(conversation) else { return }
                syncs.removeValue(forKey: conversation)?.task.cancel()
                synchronize(conversation)
            } else if reply.code == .internalError, reply.id?.isEmpty == true, reply.conversation == nil {
                // The conversation host died; the one replacing it knows neither this client nor its
                // subscriptions. Only this notice says so: a request can fail `internal` on a
                // healthy host.
                startOver()
            } else {
                protocolProblem = reply.message
            }
        case .event:
            let push = try decoder.decode(ConversationEventPush.self, from: frame.payload)
            guard opened.contains(push.conversation) else { return }
            timelines[push.conversation]?.apply(push.event, seq: push.seq, at: push.at)
            if timelines[push.conversation]?.needsCatchUp != nil { synchronize(push.conversation) }
            trimIfLong(push.conversation)
        case .listUpdate:
            upsert(try decoder.decode(ConversationListUpdate.self, from: frame.payload).summary)
        case .part, nil:
            throw ConversationSessionError.invalidReply("reply kind \(frame.kind)")
        }
    }

    private struct ReplyID: Decodable {
        let id: String
    }

    // MARK: Catch-up

    /// `restarting` swaps what is held for the newest part, which leaves the transcript as live as it was.
    private func synchronize(_ conversation: String, restarting: Bool = false) {
        guard isReady, syncs[conversation] == nil else { return }
        if !restarting { liveConversations.remove(conversation) }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.catchUp(conversation, restarting: restarting)
            if self.syncs[conversation]?.token == token { self.syncs[conversation] = nil }
        }
        syncs[conversation] = (token, task)
    }

    private func catchUp(_ conversation: String, restarting: Bool) async {
        subscriptionProblems[conversation] = nil
        var stalls = 0
        // What became of a message whose reply was lost is somewhere in what was missed.
        var wantsLatest = restarting
            || reached(conversation) == 0 && !timeline(for: conversation).hasUnsettledSend
        var sendsLatest = true
        while !Task.isCancelled, opened.contains(conversation) {
            let after = reached(conversation)
            let latest = wantsLatest ? ConversationProtocol.latestEvents : nil
            timelines[conversation]?.beginCatchUp()
            do {
                let page = try await request(
                    ConversationRequest.Subscribe(conversation: conversation, after: after, latest: latest),
                    as: ConversationPage.self
                ) { [weak self] page in
                    self?.receive(page, for: conversation, after: after)
                }
                // Cancelled means a newer catch-up has taken over.
                guard !Task.isCancelled else { return }
                let timeline = timeline(for: conversation)
                if page.live, timeline.needsCatchUp == nil {
                    liveConversations.insert(conversation)
                    trimIfLong(conversation)
                    return
                }
                // An older server, or more to send beside the newest part than fits.
                if latest != nil, page.context == nil { sendsLatest = false }
                // After a long time away the newest part is nearer than all that was missed.
                wantsLatest = sendsLatest && !isBeingRead(conversation) && !timeline.hasUnsettledSend
                    && page.head - reached(conversation) > ConversationProtocol.latestEvents
                // An empty page can still be followed by a push from beyond it, so ask again.
                stalls = reached(conversation) > after ? 0 : stalls + 1
                guard stalls < 3 else {
                    subscriptionProblems[conversation] = "The conversation could not be caught up."
                    return
                }
            } catch {
                // A dropped connection is retried by the next hello; anything else is shown.
                if isReady, !Task.isCancelled { subscriptionProblems[conversation] = error.localizedDescription }
                return
            }
        }
    }

    private func reached(_ conversation: String) -> Int {
        gathered[conversation]?.last?.seq ?? timeline(for: conversation).lastSequence
    }

    /// A transcript changes once, when all that it was missing is here, and not page by page.
    private func receive(_ page: ConversationPage, for conversation: String, after: Int) {
        guard opened.contains(conversation) else { return }
        if page.context != nil, isBeingRead(conversation), timeline(for: conversation).lastSequence > 0 {
            // Someone went to read further up since this was asked for. What is new goes at the end, and
            // a gap before it is caught up with.
            timelines[conversation]?.apply((gathered.removeValue(forKey: conversation) ?? []) + page.events)
        } else if let context = page.context {
            timelines[conversation]?.settleSent(in: gathered.removeValue(forKey: conversation) ?? [])
            timelines[conversation]?.begin(with: page.events, context: context)
        } else {
            // A reply to a catch-up that another has overtaken.
            guard reached(conversation) == after else { return }
            gathered[conversation, default: []] += page.events
            guard page.live else { return }
            timelines[conversation]?.apply(gathered.removeValue(forKey: conversation) ?? [])
        }
        // The log's opening summary can be older than the list's, e.g. after a setup
        // script moved the conversation into a worktree.
        if let summary = conversations.first(where: { $0.id == conversation }) {
            timelines[conversation]?.update(summary: summary)
        }
    }

    // MARK: Earlier parts

    /// Loads the part before what is held, until there is something more to show.
    public func loadEarlier(_ conversation: String) async {
        guard isReady, timelines[conversation]?.hasEarlier == true,
              loadingEarlier.insert(conversation).inserted else { return }
        let load = UUID()
        loads[conversation] = load
        defer {
            if loads[conversation] == load {
                loads[conversation] = nil
                loadingEarlier.remove(conversation)
                trimIfLong(conversation)
            }
        }
        // With nobody further up, it is the view at the end that has room for more.
        let fillsView = readers[conversation] == nil
        earlierProblems[conversation] = nil
        let shown = timelines[conversation]?.settledEntries.count ?? 0
        while loads[conversation] == load, let timeline = timelines[conversation], timeline.hasEarlier,
              timeline.settledEntries.count <= shown {
            let first = timeline.firstSequence
            var events: [ConversationSequencedEvent] = []
            var context: [ConversationSequencedEvent] = []
            var requests = 0
            do {
                while loads[conversation] == load, (events.first?.seq ?? first) > 1,
                      events.count < Self.earlierEvents && requests < Self.earlierRequests
                        || ConversationTimeline.missesMessage(events, context: context) {
                    requests += 1
                    let page = try await request(
                        ConversationRequest.History(conversation: conversation, before: events.first?.seq ?? first),
                        as: ConversationPage.self)
                    guard !page.events.isEmpty else {
                        throw ConversationSessionError.invalidReply("empty history")
                    }
                    events = page.events + events
                    context = (page.context ?? []) + context
                }
            } catch {
                // What did arrive is still shown, unless something in it would be missing unsaid.
                if events.isEmpty || ConversationTimeline.missesMessage(events, context: context) {
                    if loads[conversation] == load { earlierProblems[conversation] = error.localizedDescription }
                    return
                }
            }
            // The transcript went back to its newest part meanwhile.
            guard loads[conversation] == load, timelines[conversation]?.firstSequence == first else { return }
            timelines[conversation]?.prepend(events, context: context)
            if fillsView { needed[conversation] = timelines[conversation]?.heldEvents }
        }
    }

    /// Says whether a view shows something other than the end of the conversation.
    public func setReading(_ isReading: Bool, earlierPartOf conversation: String, reader: UUID) {
        if isReading {
            readers[conversation, default: []].insert(reader)
            trims.removeValue(forKey: conversation)?.cancel()
        } else if readers[conversation]?.remove(reader) != nil {
            if readers[conversation]?.isEmpty == true { readers[conversation] = nil }
            trimIfLong(conversation)
        }
    }

    private func isBeingRead(_ conversation: String) -> Bool {
        readers[conversation] != nil || loadingEarlier.contains(conversation)
    }

    private func isLong(_ conversation: String) -> Bool {
        guard let timeline = timelines[conversation], timeline.isWindowed else { return false }
        // Twice what fills the view, or letting go of it would have it asked for again.
        let limit = max(Self.heldEventLimit, 2 * (needed[conversation] ?? 0))
        return timeline.heldEvents > limit && readers[conversation] == nil
    }

    private func trimIfLong(_ conversation: String) {
        guard isLong(conversation), trims[conversation] == nil else { return }
        trims[conversation] = Task { [weak self, trimDelay] in
            // Someone who just came back to the end may be on the way up again.
            guard (try? await Task.sleep(for: trimDelay)) != nil, let self else { return }
            self.trims[conversation] = nil
            self.trim(conversation)
        }
    }

    /// Lets go of everything but the newest part. A text being written would be blank for a moment.
    private func trim(_ conversation: String) {
        guard isLong(conversation), liveConversations.contains(conversation), !loadingEarlier.contains(conversation),
              timelines[conversation]?.isStreaming == false else { return }
        synchronize(conversation, restarting: true)
    }

    private func makeTimeline(_ conversation: String) -> ConversationTimeline {
        var timeline = ConversationTimeline(summary: conversations.first { $0.id == conversation },
                                            localClient: client)
        timeline.local = unlogged[conversation] ?? []
        return timeline
    }

    private func upsert(_ summary: ConversationSummary) {
        if let index = conversations.firstIndex(where: { $0.id == summary.id }) {
            conversations[index] = summary
        } else {
            conversations.insert(summary, at: 0)
        }
        timelines[summary.id]?.update(summary: summary)
    }
}
