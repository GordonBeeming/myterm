import Foundation

/// A stand-in MyTerm server that replays a recorded conversation, for previews, screenshots and tests.
public actor ScriptedConversationTransport: ConversationTransport {
    public nonisolated let events: AsyncStream<ConversationTransportEvent>
    public nonisolated let isRelayed: Bool
    private nonisolated let continuation: AsyncStream<ConversationTransportEvent>.Continuation

    private let conversation: String
    private let pageSize: Int
    private var log: [ConversationSequencedEvent]
    private var details: [String: ConversationItemDetailResult]
    private var sendsLatest = true
    private var features = [ConversationFeature.catalogue, ConversationFeature.end, ConversationFeature.images,
                            ConversationFeature.promptGroups,
                            ConversationFeature.steer, ConversationFeature.stopBackground]
    private var catalogue = ScriptedConversationTransport.sampleCatalogue
    private var routeFeatures: [String]?
    private var clientIDs: [String] = []
    private var isConnected = true
    private var isLive = false
    private var unanswered: Set<ConversationRequestKind> = []
    private var sent: [String: String] = [:]
    private var hellosToRefuse = 0
    private var listIsTruncated = false
    private var errors: [ConversationRequestKind: ConversationErrorCode] = [:]
    private var handling: ConversationRequestKind?
    private var held: ConversationRequestKind?
    private var waiting: [CheckedContinuation<Void, Never>] = []
    public private(set) var received: [ConversationFrame] = []

    public init(events log: [ConversationSequencedEvent], pageSize: Int = ConversationProtocol.maximumHistoryLimit,
                details: [String: ConversationItemDetailResult] = [:], isRelayed: Bool = false) {
        self.isRelayed = isRelayed
        (events, continuation) = AsyncStream.makeStream(of: ConversationTransportEvent.self)
        self.log = log
        self.pageSize = max(1, pageSize)
        self.details = details
        let created = log.lazy.compactMap { entry -> String? in
            if case .created(let summary) = entry.event { summary.id } else { nil }
        }.first
        conversation = created ?? "scripted"
        continuation.yield(.connected)
    }

    /// Reads a fixture with one `{"seq", "event"}` object per line.
    public init(jsonl: Data, pageSize: Int = ConversationProtocol.maximumHistoryLimit,
                isRelayed: Bool = false) throws {
        let decoder = JSONDecoder()
        let log = try jsonl.split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(ConversationSequencedEvent.self, from: Data($0))
        }
        self.init(events: log, pageSize: pageSize, isRelayed: isRelayed)
    }

    // MARK: Driving the script

    public func disconnect() {
        isConnected = false
        isLive = false
        continuation.yield(.disconnected)
    }

    public func reconnect() {
        isConnected = true
        isLive = false
        continuation.yield(.connected)
    }

    /// Adds to the log, pushing it if a subscriber is live.
    public func append(_ event: ConversationEvent, at: Date? = nil) throws {
        let entry = ConversationSequencedEvent(seq: (log.last?.seq ?? 0) + 1, event: event, at: at)
        log.append(entry)
        if isLive { try push(event, seq: entry.seq, at: at) }
    }

    /// Pushes a frame that is not added to the log, e.g. a live-only delta.
    public func push(_ event: ConversationEvent, seq: Int? = nil, at: Date? = nil) throws {
        try reply(.event, ConversationEventPush(conversation: conversation, seq: seq, event: event, at: at))
    }

    /// Stops pushing and says so, as a server does to a client that fell behind.
    public func dropSubscriber() throws {
        isLive = false
        try reply(.error, ConversationErrorReply(
            id: "", code: .busy, message: "This client fell behind.", conversation: conversation))
    }

    /// Behaves as a relay does when the conversation host dies with nothing pending.
    public func restartHost() throws {
        isLive = false
        try reply(.error, ConversationErrorReply(
            id: "", code: .internalError, message: "The conversation host stopped."))
    }

    /// Later lists say that conversations were left out.
    public func truncateList(_ truncated: Bool) {
        listIsTruncated = truncated
    }

    /// Answers the next hellos `unsupported`, as while a host is restarting.
    public func refuseHellos(_ count: Int) {
        hellosToRefuse = count
    }

    /// The next request of this kind is carried out but answered with an error. For a host that
    /// dies after storing what it was sent, follow with `restartHost`.
    public func answerWithError(to kind: ConversationRequestKind, code: ConversationErrorCode) {
        errors[kind] = code
    }

    /// What later `itemDetail` requests for this item answer.
    public func setDetail(_ detail: ConversationItemDetailResult) {
        details[detail.item] = detail
    }

    /// What later `catalogue` requests answer.
    public func setCatalogue(_ catalogue: ConversationCatalogue) {
        self.catalogue = catalogue
    }

    /// What later hellos list; empty behaves as an older server.
    public func setFeatures(_ features: [String]) {
        self.features = features
    }

    /// Whether the newest part of the log can be had alone; without it this behaves as an older server.
    public func setSendsLatest(_ sends: Bool) {
        sendsLatest = sends
    }

    /// What later hellos say the relay route carries.
    public func setRouteFeatures(_ features: [String]?) {
        routeFeatures = features
    }

    /// What later hellos call the client; empty behaves as an older server.
    public func setClientIDs(_ ids: [String]) {
        clientIDs = ids
    }

    public static let sampleCatalogue = ConversationCatalogue(
        agent: .scripted, state: .ready, triggers: ["/": .list, "$": .list],
        entries: [
            ConversationCatalogueEntry(name: "compact", trigger: "/", kind: .command,
                                       description: "Free up context by summarising the conversation",
                                       argumentHint: "[instructions]", source: .builtin),
            ConversationCatalogueEntry(name: "core:review", trigger: "/", kind: .skill,
                                       description: "Review code at a chosen depth",
                                       argumentHint: "[target] [--depth auto | quick | deep]",
                                       source: .plugin, plugin: "core", aliases: ["review"]),
            ConversationCatalogueEntry(name: "old-notes", trigger: "/", kind: .command,
                                       description: "Turned off in settings", source: .user, enabled: false),
            ConversationCatalogueEntry(name: "ping", trigger: "$", kind: .skill,
                                       description: "Replies with a fixed code word", source: .project),
        ])

    /// Requests of this kind wait to be carried out until `release`.
    public func hold(_ kind: ConversationRequestKind) {
        held = kind
    }

    public func release() {
        held = nil
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// The next request of this kind is carried out but gets no reply.
    public func dropReply(to kind: ConversationRequestKind) {
        unanswered.insert(kind)
    }

    public func requests(of kind: ConversationRequestKind) -> [ConversationFrame] {
        received.filter { $0.kind == kind.rawValue }
    }

    // MARK: Server side

    public func send(_ frame: ConversationFrame) async throws {
        try Task.checkCancellation()
        guard isConnected else { throw ConversationSessionError.disconnected }
        received.append(frame)
        guard let kind = ConversationRequestKind(rawValue: frame.kind) else {
            throw ConversationSessionError.invalidReply("request kind \(frame.kind)")
        }
        if kind == held { await withCheckedContinuation { waiting.append($0) } }
        let decoder = JSONDecoder()
        let id = try decoder.decode(RequestID.self, from: frame.payload).id
        let answered = unanswered.remove(kind) == nil
        handling = kind

        switch kind {
        case .hello:
            if hellosToRefuse > 0 {
                hellosToRefuse -= 1
                try reply(.error, ConversationErrorReply(
                    id: id, code: .unsupported, message: "Conversations are not available."))
            } else if answered {
                try reply(.helloOk, ConversationHelloReply(
                    id: id, protocol: ConversationProtocol.version,
                    agents: [ConversationAgentInfo(agent: .scripted, available: true)], features: features,
                    routeFeatures: routeFeatures, clientIds: clientIDs))
            }
        case .list:
            try ok(id, ConversationListResult(conversations: [summary()].compactMap { $0 },
                                                      truncated: listIsTruncated ? true : nil), answered)
        case .subscribe:
            let request = try decoder.decode(ConversationRequest.Subscribe.self, from: frame.payload)
            guard request.conversation == conversation else {
                try reply(.error, ConversationErrorReply(id: id, code: .notFound,
                                                         message: "There is no such conversation."))
                return
            }
            if let latest = request.latest, sendsLatest {
                isLive = true
                let page = Array(log.suffix(latest))
                try ok(id, ConversationPage(events: page, head: log.last?.seq ?? 0, live: true,
                                            context: Self.context(of: page, in: log)), answered)
                return
            }
            let after = log.filter { $0.seq > request.after }
            let page = Array(after.prefix(pageSize))
            isLive = page.count == after.count
            try ok(id, ConversationPage(events: page, head: log.last?.seq ?? 0, live: isLive), answered)
        case .history:
            let request = try decoder.decode(ConversationRequest.History.self, from: frame.payload)
            let limit = min(max(request.limit, 0), pageSize)
            let page = Array(log.filter { $0.seq < request.before }.suffix(limit))
            try ok(id, ConversationPage(events: page, head: log.last?.seq ?? 0, live: false,
                                        context: sendsLatest ? Self.messages(namedIn: page, of: log) : nil), answered)
        case .itemDetail:
            let request = try decoder.decode(ConversationRequest.ItemDetail.self, from: frame.payload)
            let detail = details[request.item] ?? ConversationItemDetailResult(
                item: request.item,
                input: .object(["command": .string("cargo test input")]),
                output: .string("running 3 tests\ntest result: ok. 3 passed"))
            try ok(id, detail, answered)
        case .send:
            let request = try decoder.decode(ConversationRequest.Send.self, from: frame.payload)
            let messageID = sent[id] ?? "scripted-\(sent.count + 1)"
            if sent[id] == nil {
                sent[id] = messageID
                let author = ConversationAuthor(clientId: "scripted-client", name: clientName, kind: clientKind)
                try append(.userMessage(ConversationUserMessage(
                    message: messageID, text: request.text, images: request.images, author: author, delivery: .delivered, request: id)))
            }
            try ok(id, ConversationSendResult(messageId: messageID), answered)
        case .create:
            guard let summary = summary() else {
                try reply(.error, ConversationErrorReply(id: id, code: .unsupported,
                                                         message: "This script cannot start a conversation."))
                return
            }
            try ok(id, ConversationCreateResult(summary: summary), answered)
        case .options:
            try ok(id, ConversationOptionsResult(
                agents: [ConversationAgentInfo(agent: .scripted, available: true)],
                profiles: [ConversationChoice(id: "auto", label: "Auto")],
                defaults: .init(agent: .scripted, profile: "auto", model: "script-1", reasoning: "high",
                                permissions: .ask, worktree: false),
                models: [ConversationChoice(id: "script-1", label: "Script 1"),
                         ConversationChoice(id: "script-2", label: "Script 2")],
                reasonings: ["low", "medium", "high"]), answered)
        case .folders:
            let request = try decoder.decode(ConversationRequest.Folders.self, from: frame.payload)
            let filter = request.filter ?? ""
            let entries = ["demo", "website"]
                .filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) }
                .map { ConversationFoldersResult.Entry(name: $0, isRepository: true, branch: "main") }
            try ok(id, ConversationFoldersResult(path: request.path, entries: entries, truncated: false), answered)
        case .catalogue:
            try ok(id, catalogue, answered)
        case .watchList, .answer, .interrupt, .setModel, .setReasoning, .archive, .unsubscribe, .setPermissions,
             .steer:
            if kind == .unsubscribe { isLive = false }
            try ok(id, ConversationEmptyResult(), answered)
        }
    }

    /// What a server sends beside the newest events: see `Store::context` in the server.
    static func context(of page: [ConversationSequencedEvent],
                        in log: [ConversationSequencedEvent]) -> [ConversationSequencedEvent] {
        guard let first = page.first?.seq, first > 1 else { return [] }
        var timeline = ConversationTimeline()
        timeline.apply(log)
        let waiting = Set(timeline.waitingMessages.map(\.id))
        let prompts = timeline.entries.compactMap { entry -> ConversationPromptEntry? in
            if case .prompt(let prompt) = entry { prompt } else { nil }
        }
        let groups = Set(prompts.filter(\.isOpen).compactMap(\.request.group))
        let wanted = Set(prompts.filter { $0.isOpen || $0.request.group.map(groups.contains) == true }.map(\.id))
        let earlier = log.filter { $0.seq < first }
        func last(_ isKind: (ConversationEvent) -> Bool) -> Int { earlier.last { isKind($0.event) }?.seq ?? 0 }
        let status = last { if case .statusChanged = $0 { true } else { false } }
        let state = last { if case .stateChanged = $0 { true } else { false } }
        let writing = Set(timeline.entries.compactMap { entry -> String? in
            if case .answer(let answer) = entry, answer.isStreaming { answer.id } else { nil }
        })
        let named = Set(messages(namedIn: page, of: log).map(\.seq))
        return earlier.filter { line in
            if named.contains(line.seq) { return true }
            return switch line.event {
            case .created, .agentSession, .artifactAdded: true
            case .statusChanged: line.seq == status
            case .stateChanged: line.seq == state
            case .settingsChanged: line.seq > status
            case .promptRequested(let prompt): wanted.contains(prompt.prompt)
            case .promptResolved(let resolution): wanted.contains(resolution.prompt)
            case .userMessage(let message): waiting.contains(message.message)
            case .messageDelivery(let message, _): waiting.contains(message)
            case .itemStarted(let start): writing.contains(start.item)
            default: false
            }
        }
    }

    private static func messages(namedIn page: [ConversationSequencedEvent],
                                 of log: [ConversationSequencedEvent]) -> [ConversationSequencedEvent] {
        guard let first = page.first?.seq else { return [] }
        var named: Set<String> = []
        for line in page { if case .messageDelivery(let message, _) = line.event { named.insert(message) } }
        for line in page { if case .userMessage(let message) = line.event { named.remove(message.message) } }
        return log.filter { line in
            guard line.seq < first else { return false }
            return switch line.event {
            case .userMessage(let message): named.contains(message.message)
            case .messageDelivery(let message, _): named.contains(message)
            default: false
            }
        }
    }

    private struct RequestID: Decodable {
        let id: String
    }

    private var hello: ConversationClientInfo? {
        received.last { $0.kind == ConversationRequestKind.hello.rawValue }
            .flatMap { try? JSONDecoder().decode(ConversationRequest.Hello.self, from: $0.payload).client }
    }

    private var clientName: String { hello?.name ?? "Scripted client" }
    private var clientKind: ConversationClientKind { hello?.kind ?? .test }

    private func summary() -> ConversationSummary? {
        var timeline = ConversationTimeline()
        timeline.apply(log)
        return timeline.summary
    }

    private func ok<Result: Codable & Sendable>(_ id: String, _ result: Result, _ answered: Bool) throws {
        guard answered else { return }
        if let handling, let code = errors.removeValue(forKey: handling) {
            try reply(.error, ConversationErrorReply(id: id, code: code, message: "The request failed."))
        } else {
            try reply(.ok, ConversationOkReply(id: id, result: result))
        }
    }

    private func reply(_ kind: ConversationReplyKind, _ value: some Encodable) throws {
        let frame = try ConversationFrameCodec.frame(kind, value)
        for part in try ConversationFrameCodec.split(frame, key: UUID().uuidString) {
            continuation.yield(.frame(part))
        }
    }
}
