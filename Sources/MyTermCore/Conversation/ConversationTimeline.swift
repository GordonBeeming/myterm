import Foundation

public struct ConversationMessageEntry: Hashable, Sendable {
    /// The server's message id, or the request id while the message is only known to this client.
    public var id: String
    public var text: String
    public var images: [ConversationImage] = []
    /// nil for a message this client is sending and the server has not logged.
    public var author: ConversationAuthor?
    public var delivery: ConversationDelivery
    /// The id of the send that made this message, when known.
    public var request: String?
    /// It was sent while the agent was busy, so there is something for it to wait for. One sent to
    /// an agent at rest passes through the same deliveries on its way straight in.
    public var isBehindTurn = false

    /// MyTerm wrote it, not a person.
    public var isFromMyTerm: Bool { author?.kind == .server }

    /// The agent has not taken it up, so it has no place in the conversation yet.
    public var isWaiting: Bool {
        // MyTerm's note is not something the person can steer or take back.
        guard isBehindTurn, !isFromMyTerm else { return false }
        return switch delivery {
        case .queued, .steering: true
        // Once logged, this is a message on its way into the agent.
        case .sending: author == nil
        case .delivered, .undelivered, .uncertain, .other: false
        }
    }
}

public struct ConversationItemRow: Hashable, Sendable, Identifiable {
    public var id: String
    public var kind: ConversationItemKind
    public var tool: String?
    public var parent: String?
    public var headline: String
    /// nil while the item is running, or if its turn ended without completing it.
    public var status: ConversationItemStatus?
    public var durationMs: Int?
}

public struct ConversationWorkGroup: Hashable, Sendable, Identifiable {
    public var id: String
    public var turn: String
    public var isRunning: Bool
    public var isCurrent = true
    public var turnDurationMs: Int?
    public var status: ConversationTurnStatus?
    public var durationMs: Int?
    public var toolCalls: Int
    /// What the agent is doing now.
    public var headline: String?
    public var items: [ConversationItemRow]

    fileprivate mutating func refreshActivity() {
        headline = items.last { $0.status == nil }?.headline
        isRunning = headline != nil
    }
}

public struct ConversationAnswerEntry: Hashable, Sendable, Identifiable {
    public var id: String
    public var turn: String
    public var text: String
    public var isStreaming: Bool
    public var isTruncated: Bool
}

public struct ConversationPromptEntry: Hashable, Sendable, Identifiable {
    public var request: ConversationPrompt
    public var resolution: ConversationPromptResolution?

    public var id: String { request.prompt }
    public var isOpen: Bool { resolution == nil }
}

/// The questions one agent call asked, which it hears about only once all of them are answered.
public struct ConversationPromptGroup: Hashable, Sendable, Identifiable {
    public var id: String
    /// In the order the agent asked them.
    public var prompts: [ConversationPromptEntry]

    /// How many the agent asked, which can be more than have arrived.
    public var count: Int { max(prompts.count, prompts.compactMap(\.request.count).max() ?? 0) }

    public var isAnswered: Bool {
        prompts.count == count && prompts.allSatisfy { $0.resolution?.outcome == .answered }
    }

    public var isOpen: Bool { prompts.contains { $0.isOpen } }
}

public struct ConversationSettingsNote: Hashable, Sendable, Identifiable {
    public var id: Int
    public var change: ConversationSettingsChange
    /// True when the agent had already been given a message, so changing model or reasoning costs its cache.
    public var losesCache: Bool

    public var text: String {
        var sentences: [String] = []
        if let model = change.model { sentences.append("Model changed to \(model).") }
        if let reasoning = change.reasoning { sentences.append("Reasoning changed to \(reasoning).") }
        if let permissions = change.permissions { sentences.append("Permissions changed to \(permissions.value).") }
        if losesCache, change.model != nil || change.reasoning != nil {
            sentences.append("The agent's cache starts again.")
        }
        return sentences.joined(separator: " ")
    }
}

public struct ConversationErrorEntry: Hashable, Sendable, Identifiable {
    public var id: Int
    public var failure: ConversationFailure
}

public enum ConversationEntry: Hashable, Sendable, Identifiable {
    case userMessage(ConversationMessageEntry)
    case work(ConversationWorkGroup)
    case answer(ConversationAnswerEntry)
    case prompt(ConversationPromptEntry)
    case openedPage(ConversationOpenRequest)
    case settingsNote(ConversationSettingsNote)
    case error(ConversationErrorEntry)

    public var id: String {
        switch self {
        case .userMessage(let entry): "message:\(entry.id)"
        case .work(let group): "work:\(group.id)"
        case .answer(let entry): "answer:\(entry.id)"
        case .prompt(let entry): "prompt:\(entry.id)"
        case .openedPage(let request): "open:\(request.open)"
        case .settingsNote(let note): "settings:\(note.id)"
        case .error(let entry): "error:\(entry.id)"
        }
    }

    var waitingMessage: ConversationMessageEntry? {
        if case .userMessage(let message) = self, message.isWaiting { message } else { nil }
    }
}

public struct ConversationArtifacts: Hashable, Sendable {
    public private(set) var all: [ConversationArtifact] = []

    public init() {}

    public var pullRequests: [ConversationArtifact] { all.filter { $0.kind == .pullRequest } }
    public var issues: [ConversationArtifact] { all.filter { $0.kind == .issue } }
    public var opened: [ConversationArtifact] { all.filter { $0.kind == .opened } }
    public var links: [ConversationArtifact] { all.filter { $0.kind == .link } }
    public var files: [ConversationArtifact] { all.filter { $0.kind == .file } }
    /// Kinds this build does not know, so nothing collected is hidden.
    public var other: [ConversationArtifact] {
        all.filter { if case .other = $0.kind { true } else { false } }
    }
    public var isEmpty: Bool { all.isEmpty }

    mutating func add(_ artifact: ConversationArtifact) {
        if let index = all.firstIndex(where: { $0.artifact == artifact.artifact }) {
            all[index] = artifact
        } else {
            all.append(artifact)
        }
    }
}

public enum ConversationItemDetail: Hashable, Sendable {
    case loading
    case loaded(ConversationItemDetailResult, raw: Bool)
    case failed(String)
}

/// What a conversation view renders. The logged part is a pure function of the events applied
/// in sequence order; messages still being sent sit beside it until the log carries them.
///
/// It can hold only the end of a log. Its entries are then the last ones of the whole transcript:
/// work whose beginning is not held is left out until the events before it are.
public struct ConversationTimeline: Sendable {
    public private(set) var summary: ConversationSummary?
    public private(set) var state: ConversationState
    public private(set) var status = ConversationStatus()
    public private(set) var artifacts = ConversationArtifacts()
    public private(set) var agentSessionID: String?
    public private(set) var lastSequence = 0
    /// Set to the last applied sequence when an event arrives from beyond it.
    public private(set) var needsCatchUp: Int?
    public var details: [String: ConversationItemDetail] = [:]
    /// Items that completed after their detail was asked for, so what is held may be only part of it.
    public internal(set) var staleDetails: Set<String> = []

    /// The first event held; those before it are only known by `context`.
    public private(set) var firstSequence = 1
    /// Whether the server sends the end of a log alone, so that the part before it can be let go.
    public private(set) var isWindowed = false
    /// How many times it started again from the newest part, leaving the earlier ones behind.
    public private(set) var beginnings = 0
    /// The held events, kept so that the entries can be made again with earlier ones in front.
    private var log: [ConversationSequencedEvent] = []
    /// The events before `firstSequence` that the held ones depend on.
    private var context: [ConversationSequencedEvent] = []
    private var startedTurns: Set<String> = []
    /// Turns with a held event that the work after it can be told apart by.
    private var joinedTurns: Set<String> = []

    /// Where in the log each page was asked to be opened.
    public private(set) var openSequences: [String: Int] = [:]

    private var logged: [ConversationEntry] = []
    /// When each entry last got something from the agent or the person, by its id.
    private var times: [String: Date] = [:]
    var local: [LocalMessage] = []
    /// How many of `logged` are waiting, so that the usual none costs no search.
    private var waitingCount = 0
    private var hasUserMessage = false
    private let localClient: ConversationClientInfo?

    struct LocalMessage: Sendable {
        var entry: ConversationMessageEntry
        var messageID: String?
        let sentAfter: Int
    }

    public init(summary: ConversationSummary? = nil, localClient: ConversationClientInfo? = nil) {
        self.summary = summary
        self.state = summary?.state ?? .idle
        self.localClient = localClient
    }

    /// Whether the conversation goes further back than what is held.
    public var hasEarlier: Bool { firstSequence > 1 }
    /// None when the server cannot send the end of a log alone, as all of it then has to stay.
    var heldEvents: Int { log.count }
    var isStreaming: Bool {
        logged.contains { if case .answer(let answer) = $0 { answer.isStreaming } else { false } }
    }

    /// Whether a message may have reached the log without this client knowing.
    var hasUnsettledSend: Bool { local.contains { $0.entry.delivery != .undelivered } }

    var isSending: Bool { local.contains { $0.entry.delivery == .sending } }

    /// Messages still waiting come after everything the agent has done, whenever they were written.
    public var entries: [ConversationEntry] {
        settledEntries + waitingMessages.map { .userMessage($0) }
    }

    /// The conversation so far, without the messages still waiting.
    public var settledEntries: [ConversationEntry] {
        let settled = waitingCount == 0 ? logged : logged.filter { $0.waitingMessage == nil }
        return settled + local.filter { !$0.entry.isWaiting }.map { .userMessage($0.entry) }
    }

    /// When a message was sent, when an answer was finished, or when work last moved on. Nil for
    /// what was logged before servers kept it.
    public func time(of entry: ConversationEntry) -> Date? { times[entry.id] }

    /// The entries that an event says something new about.
    private func touched(by event: ConversationEvent, seq: Int) -> [String] {
        switch event {
        case .userMessage(let message): ["message:\(message.message)"]
        case .turnStarted(let turn): ["work:\(turn)"]
        case .turnCompleted(let result):
            if let index = latestWorkIndex(result.turn), case .work(let group) = logged[index], group.items.isEmpty {
                [logged[index].id]
            } else {
                []
            }
        case .itemStarted(let start): entriesForItem(start.item)
        case .itemCompleted(let completion): entriesForItem(completion.item)
        case .promptRequested(let prompt): ["prompt:\(prompt.prompt)"]
        case .promptResolved(let resolution): ["prompt:\(resolution.prompt)"]
        case .openRequested(let request): ["open:\(request.open)"]
        case .settingsChanged: ["settings:\(seq)"]
        case .failure: ["error:\(seq)"]
        default: []
        }
    }

    private func latestWorkIndex(_ turn: String) -> Int? {
        logged.lastIndex {
            if case .work(let group) = $0 { return group.turn == turn }
            return false
        }
    }

    private func workIndex(containing item: String) -> Int? {
        logged.lastIndex {
            if case .work(let group) = $0 { return group.items.contains { $0.id == item } }
            return false
        }
    }

    private func entriesForItem(_ item: String) -> [String] {
        if let index = workIndex(containing: item) { return [logged[index].id] }
        return ["answer:\(item)"]
    }

    /// In the order the agent will get them.
    public var waitingMessages: [ConversationMessageEntry] {
        let queued = waitingCount == 0 ? [] : logged.compactMap(\.waitingMessage)
        return queued + local.map(\.entry).filter(\.isWaiting)
    }

    public func promptGroup(_ group: String) -> ConversationPromptGroup? {
        let prompts = logged.compactMap { entry -> ConversationPromptEntry? in
            if case .prompt(let prompt) = entry, prompt.request.group == group { prompt } else { nil }
        }
        guard !prompts.isEmpty else { return nil }
        return ConversationPromptGroup(
            id: group, prompts: prompts.sorted { ($0.request.index ?? .max) < ($1.request.index ?? .max) })
    }

    /// Applies one event. A sequence already applied changes nothing; one past the next
    /// sets `needsCatchUp`. Live-only events have no sequence.
    public mutating func apply(_ event: ConversationEvent, seq: Int?, at: Date? = nil) {
        guard let seq else {
            applyLive(event)
            return
        }
        guard seq > lastSequence else { return }
        guard seq == lastSequence + 1 else {
            needsCatchUp = lastSequence
            return
        }
        lastSequence = seq
        needsCatchUp = nil
        if isWindowed { log.append(ConversationSequencedEvent(seq: seq, event: event, at: at)) }
        applyTimed(event, seq: seq, at: at)
    }

    private mutating func applyTimed(_ event: ConversationEvent, seq: Int, at: Date?) {
        applyLogged(event, seq: seq)
        if let at {
            for id in touched(by: event, seq: seq) where index(of: id) != nil { times[id] = at }
        }
    }

    // MARK: Holding part of the log

    /// Starts again from the end of the log and the earlier events it depends on.
    mutating func begin(with events: [ConversationSequencedEvent], context: [ConversationSequencedEvent]) {
        isWindowed = true
        beginnings += 1
        firstSequence = events.first?.seq ?? 1
        log = Self.withoutPassingStates(events)
        self.context = context
        needsCatchUp = nil
        rebuild()
        lastSequence = events.last?.seq ?? 0
        let held = heldItems
        details = details.filter { held.contains($0.key) }
        staleDetails.formIntersection(held)
    }

    /// The tool calls and the like that are in the transcript as it is held.
    public var heldItems: Set<String> {
        Set(logged.flatMap { entry -> [String] in
            if case .work(let group) = entry { group.items.map(\.id) } else { [] }
        })
    }

    /// Lets go of the sent messages that `events` have, for events that are not shown themselves or
    /// come in front of what is. Only by name: the same text may have been sent before.
    mutating func settleSent(in events: [ConversationSequencedEvent]) {
        guard !local.isEmpty else { return }
        for case .userMessage(let message) in events.map(\.event) {
            local.removeAll { $0.messageID == message.message || $0.entry.id == message.request }
        }
    }

    /// Whether `events` report on a message that is in neither them nor `context`.
    static func missesMessage(_ events: [ConversationSequencedEvent],
                              context: [ConversationSequencedEvent]) -> Bool {
        var held: Set<String> = []
        for case .userMessage(let message) in (context + events).map(\.event) { held.insert(message.message) }
        return events.contains {
            if case .messageDelivery(let message, _) = $0.event { !held.contains(message) } else { false }
        }
    }

    /// Puts the events just before the held ones in front of them.
    mutating func prepend(_ events: [ConversationSequencedEvent], context earlier: [ConversationSequencedEvent]) {
        guard isWindowed, let first = events.first, events.last?.seq == firstSequence - 1 else { return }
        firstSequence = first.seq
        log = Self.withoutPassingStates(events) + log
        var seen: Set<Int> = []
        context = (earlier + context).filter { $0.seq < first.seq && seen.insert($0.seq).inserted }
            .sorted { $0.seq < $1.seq }
        settleSent(in: events + earlier)
        // The others were matched to the log when it was new.
        let sending = local
        // What was said of the state since and never logged is not in the events.
        let (state, summary) = (state, summary)
        local = []
        rebuild()
        local = sending
        self.state = state
        self.summary = summary
    }

    /// About half of a log says what the agent was doing at the time, which nothing shows later.
    /// Whether it was busy does matter, to the messages sent meanwhile.
    private static func withoutPassingStates(_ events: [ConversationSequencedEvent]) -> [ConversationSequencedEvent] {
        var kept: [ConversationSequencedEvent] = []
        kept.reserveCapacity(events.count)
        var last: (place: Int, isInTurn: Bool)?
        for line in events {
            if case .stateChanged(let state) = line.event {
                // The newest of a run stands for all of it, as it is the one still true at the end.
                if let held = last, held.isInTurn == state.isInTurn {
                    kept[held.place] = ConversationSequencedEvent(
                        seq: kept[held.place].seq, event: line.event, at: kept[held.place].at)
                    continue
                }
                last = (kept.count, state.isInTurn)
            }
            kept.append(line)
        }
        return kept
    }

    private mutating func rebuild() {
        let before = logged
        // Items do not complete again by being read again.
        let stale = staleDetails
        defer { staleDetails = stale }
        logged = []
        times = [:]
        waitingCount = 0
        artifacts = ConversationArtifacts()
        startedTurns = []
        joinedTurns = []
        openSequences = [:]
        // A log that goes back further began with a message.
        hasUserMessage = hasEarlier
        for line in context { applyContext(line) }

        // Up to the first work that can be told apart, some of what belongs between the entries is
        // not known to be missing, so none of it shows.
        var start = hasEarlier ? log.firstIndex { Self.beginsWork($0.event) } ?? log.count : 0
        // Nothing can be missing between these and that work, such as the message that began it.
        while start > 0, Self.standsAlone(log[start - 1].event) { start -= 1 }
        let asking = hasEarlier ? openGroups() : []
        for (index, line) in log.enumerated() {
            if index == start, hasEarlier { keepOnlyUnsettled(asking) }
            applyTimed(line.event, seq: line.seq, at: line.at)
        }
        if start == log.count, hasEarlier { keepOnlyUnsettled(asking) }
        keepUnlogged(of: before)
    }

    private static func standsAlone(_ event: ConversationEvent) -> Bool {
        switch event {
        case .userMessage, .messageDelivery, .stateChanged, .statusChanged, .settingsChanged, .agentSession,
             .artifactAdded: true
        default: false
        }
    }

    private static func beginsWork(_ event: ConversationEvent) -> Bool {
        switch event {
        case .turnStarted: true
        case .itemStarted(let start): start.kind == .text && start.parent == nil
        default: false
        }
    }

    /// The groups of questions that still have an open one. All of a group is answered together, so
    /// the questions of it that were answered already have to be there too.
    private func openGroups() -> Set<String> {
        var open: [String: String] = [:]
        for line in context + log {
            switch line.event {
            case .promptRequested(let prompt): open[prompt.prompt] = prompt.group
            case .promptResolved(let resolution): open[resolution.prompt] = nil
            default: break
            }
        }
        return Set(open.values)
    }

    /// Leaves the questions that are open, the messages still waiting and the answer being written.
    private mutating func keepOnlyUnsettled(_ asking: Set<String>) {
        let prompts = logged.compactMap { entry -> ConversationPromptEntry? in
            if case .prompt(let prompt) = entry, prompt.isOpen { prompt } else { nil }
        }
        let groups = asking.union(prompts.compactMap(\.request.group))
        logged.removeAll { entry in
            switch entry {
            case .answer(let answer): !answer.isStreaming
            case .userMessage(let message): !message.isWaiting
            case .prompt(let prompt): !prompt.isOpen && prompt.request.group.map(groups.contains) != true
            default: true
            }
        }
    }

    private mutating func applyContext(_ line: ConversationSequencedEvent) {
        switch line.event {
        // Its note belongs to the part that is not held.
        case .settingsChanged(let change):
            apply(model: change.model, reasoning: change.reasoning, permissions: change.permissions)
        case .itemStarted(let start):
            applyTimed(line.event, seq: line.seq, at: line.at)
            // The answer being written. Work may have begun between it and what is held.
            joinedTurns.remove(start.turn)
        case .userMessage(let message):
            applyTimed(line.event, seq: line.seq, at: line.at)
            // The agent was busy when it was written, or it would not be reported on this much later.
            guard message.delivery == .queued || message.delivery == .steering,
                  let index = index(of: "message:\(message.message)"),
                  case .userMessage(var entry) = logged[index], !entry.isWaiting else { return }
            entry.isBehindTurn = true
            logged[index] = .userMessage(entry)
            if entry.isWaiting { waitingCount += 1 }
        default:
            applyTimed(line.event, seq: line.seq, at: line.at)
        }
    }

    /// Puts back what was only ever told live.
    private mutating func keepUnlogged(of before: [ConversationEntry]) {
        for entry in before {
            switch entry {
            case .answer(let old) where old.isStreaming && !old.text.isEmpty:
                guard let index = index(of: entry.id), case .answer(var answer) = logged[index],
                      answer.isStreaming else { continue }
                answer.text = old.text
                logged[index] = .answer(answer)
            case .work(let old) where old.isRunning:
                for item in old.items where item.status == nil {
                    updateGroup(containing: item.id) { group, row in
                        guard group.items[row].status == nil else { return }
                        group.items[row].headline = item.headline
                        if group.isRunning { group.headline = old.headline }
                    }
                }
            case .userMessage(let old) where old.isWaiting:
                guard let index = index(of: entry.id), case .userMessage(var message) = logged[index],
                      !message.isWaiting else { continue }
                message.isBehindTurn = true
                logged[index] = .userMessage(message)
                if message.isWaiting { waitingCount += 1 }
            default: continue
            }
        }
    }

    /// A new page is being asked for from `lastSequence`; only a gap seen from here on counts.
    mutating func beginCatchUp() {
        needsCatchUp = nil
    }

    public mutating func apply(_ events: [ConversationSequencedEvent]) {
        for event in events { apply(event.event, seq: event.seq, at: event.at) }
    }

    /// Takes a newer summary from the list without disturbing the log.
    public mutating func update(summary: ConversationSummary) {
        self.summary = summary
        if lastSequence == 0 { state = summary.state }
    }

    // MARK: Messages being sent

    mutating func addLocalMessage(id: String, text: String, images: [ConversationImage] = []) {
        local.removeAll { $0.entry.id == id }
        local.append(LocalMessage(
            entry: ConversationMessageEntry(
                id: id, text: text, images: images, author: nil, delivery: .sending, request: id,
                isBehindTurn: isBusy),
            messageID: nil, sentAfter: lastSequence))
    }

    /// The server accepted the message as `messageID`; the log may already hold it.
    mutating func acceptLocalMessage(id: String, messageID: String) {
        guard let index = local.firstIndex(where: { $0.entry.id == id }) else { return }
        if logged.contains(where: { $0.id == "message:\(messageID)" }) {
            local.remove(at: index)
        } else {
            local[index].messageID = messageID
        }
    }

    mutating func markLocalMessage(id: String, delivery: ConversationDelivery) {
        guard let index = local.firstIndex(where: { $0.entry.id == id }) else { return }
        local[index].entry.delivery = delivery
    }

    /// Between two turns with more queued, the agent is about to be busy again.
    private var isBusy: Bool { state.isInTurn || !waitingMessages.isEmpty }

    /// Takes out the message this client was sending that the log now carries, and returns it.
    private mutating func reconcile(_ message: ConversationUserMessage, seq: Int) -> ConversationMessageEntry? {
        if let index = local.firstIndex(where: { $0.messageID == message.message }) {
            return local.remove(at: index).entry
        }
        if let request = message.request {
            guard let index = local.firstIndex(where: { $0.entry.id == request }) else { return nil }
            return local.remove(at: index).entry
        }
        // Nothing MyTerm wrote can be a message this client is still sending.
        guard message.author.kind != .server else { return nil }
        // A server that does not echo the request leaves nothing to match when the reply is lost or
        // late. The same text from a client with this one's name, logged after the send, is that message.
        guard let localClient, message.author.name == localClient.name,
              message.author.kind == localClient.kind,
              let index = local.firstIndex(where: {
                  $0.messageID == nil && $0.sentAfter < seq && $0.entry.text == message.text
                      && $0.entry.delivery != .undelivered
              }) else { return nil }
        return local.remove(at: index).entry
    }

    // MARK: Reducer

    private mutating func applyLogged(_ event: ConversationEvent, seq: Int) {
        switch event {
        case .created(let summary):
            self.summary = summary
            state = summary.state
            status.model = summary.model
            status.reasoning = summary.reasoning
            status.permissions = summary.permissions
            status.folder = summary.folder
        case .agentSession(let sessionId):
            agentSessionID = sessionId
        case .userMessage(let message):
            hasUserMessage = true
            let sent = reconcile(message, seq: seq)
            let entry = ConversationEntry.userMessage(ConversationMessageEntry(
                id: message.message, text: message.text, images: message.images ?? [], author: message.author,
                delivery: message.delivery, request: message.request, isBehindTurn: sent?.isBehindTurn == true || isBusy))
            if let index = index(of: entry.id) {
                if logged[index].waitingMessage != nil { waitingCount -= 1 }
                logged[index] = entry
            } else {
                logged.append(entry)
            }
            if entry.waitingMessage != nil { waitingCount += 1 }
        case .messageDelivery(let message, let delivery):
            setDelivery(delivery, of: message)
        case .turnStarted(let turn):
            startedTurns.insert(turn)
            joinedTurns.insert(turn)
            if latestWorkIndex(turn) == nil { addGroup(id: turn, turn: turn) }
        case .turnCompleted(let result):
            completeTurn(result)
        case .itemStarted(let start):
            startItem(start)
        case .itemCompleted(let completion):
            completeItem(completion)
        case .promptRequested(let prompt):
            let entry = ConversationEntry.prompt(ConversationPromptEntry(request: prompt))
            if index(of: entry.id) == nil { logged.append(entry) }
        case .promptResolved(let resolution):
            guard let index = index(of: "prompt:\(resolution.prompt)"),
                  case .prompt(var entry) = logged[index] else { return }
            entry.resolution = resolution
            logged[index] = .prompt(entry)
        case .artifactAdded(let artifact):
            artifacts.add(artifact)
        case .openRequested(let request):
            let entry = ConversationEntry.openedPage(request)
            if openSequences[request.open] == nil { openSequences[request.open] = seq }
            if index(of: entry.id) == nil { logged.append(entry) }
        case .statusChanged(let snapshot):
            status = snapshot
            if let folder = snapshot.folder { summary?.folder = folder }
            apply(model: snapshot.model, reasoning: snapshot.reasoning, permissions: snapshot.permissions)
        case .stateChanged(let new):
            state = new
            summary?.state = new
            if new.kind == .working, let headline = new.headline {
                // The turn headline may describe an earlier group or a streaming reply.
                updateRunningGroup { if $0.items.isEmpty { $0.headline = headline } }
            }
        case .settingsChanged(let change):
            apply(model: change.model, reasoning: change.reasoning, permissions: change.permissions)
            logged.append(.settingsNote(ConversationSettingsNote(id: seq, change: change, losesCache: hasUserMessage)))
        case .failure(let failure):
            logged.append(.error(ConversationErrorEntry(id: seq, failure: failure)))
        case .itemDelta, .itemHeadline:
            applyLive(event)
        case .unknown:
            break
        }
    }

    private mutating func apply(model: String?, reasoning: String?, permissions: ConversationPermissions?) {
        if let model {
            status.model = model
            summary?.model = model
        }
        if let reasoning {
            status.reasoning = reasoning
            summary?.reasoning = reasoning
        }
        if let permissions {
            status.permissions = permissions
            summary?.permissions = permissions
        }
    }

    private mutating func applyLive(_ event: ConversationEvent) {
        switch event {
        case .itemDelta(let item, let offset, let text):
            // The offset counts UTF-8 bytes. Offset zero is the answer from its start, which a
            // server can send to a client that joined part way. Any other mismatch means a delta
            // was missed; the completed item carries the whole answer.
            guard let index = index(of: "answer:\(item)"), case .answer(var answer) = logged[index],
                  answer.isStreaming, offset == 0 || offset == answer.text.utf8.count else { return }
            answer.text = offset == 0 ? text : answer.text + text
            logged[index] = .answer(answer)
        case .itemHeadline(let item, let headline):
            updateGroup(containing: item) { group, row in
                group.items[row].headline = headline
                if group.isRunning { group.headline = headline }
            }
        case .stateChanged(let new):
            // The server could not save it yet. The log says it again once it can.
            state = new
            summary?.state = new
        default:
            break
        }
    }

    private func index(of entryID: String) -> Int? {
        logged.lastIndex { $0.id == entryID }
    }

    private mutating func setDelivery(_ delivery: ConversationDelivery, of id: String) {
        guard let index = index(of: "message:\(id)"), case .userMessage(var message) = logged[index] else { return }
        let wasWaiting = message.isWaiting
        message.delivery = delivery
        waitingCount += (message.isWaiting ? 1 : 0) - (wasWaiting ? 1 : 0)
        if wasWaiting, !message.isWaiting {
            // Its place is where the agent took it up, not where it was written.
            logged.remove(at: index)
            // One steered too late to be read gets a turn of its own, which starts before it is.
            if case .work(let group)? = logged.last, group.isRunning, group.items.isEmpty {
                logged.insert(.userMessage(message), at: logged.count - 1)
            } else {
                logged.append(.userMessage(message))
            }
        } else {
            logged[index] = .userMessage(message)
        }
    }

    @discardableResult
    private mutating func addGroup(id: String, turn: String) -> Int {
        logged.append(.work(ConversationWorkGroup(id: id, turn: turn, isRunning: true, toolCalls: 0, items: [])))
        return logged.count - 1
    }

    private mutating func updateRunningGroup(_ change: (inout ConversationWorkGroup) -> Void) {
        for index in logged.indices.reversed() {
            if case .work(var group) = logged[index], group.isCurrent, group.isRunning {
                change(&group)
                logged[index] = .work(group)
                return
            }
        }
    }

    private mutating func updateGroup(containing item: String,
                                      _ change: (inout ConversationWorkGroup, Int) -> Void) {
        guard let index = workIndex(containing: item), case .work(var group) = logged[index],
              let row = group.items.firstIndex(where: { $0.id == item }) else { return }
        change(&group, row)
        logged[index] = .work(group)
    }

    private mutating func startItem(_ start: ConversationItemStart) {
        // A subagent's text belongs to its parent's work, not to the answer.
        if start.kind == .text, start.parent == nil {
            joinedTurns.insert(start.turn)
            if index(of: "answer:\(start.item)") == nil {
                if let index = latestWorkIndex(start.turn), case .work(var group) = logged[index] {
                    if group.items.isEmpty {
                        // The placeholder at turn start would otherwise sit above the greeting.
                        times.removeValue(forKey: logged[index].id)
                        logged.remove(at: index)
                    } else {
                        group.isCurrent = false
                        group.refreshActivity()
                        logged[index] = .work(group)
                    }
                }
                logged.append(.answer(ConversationAnswerEntry(
                    id: start.item, turn: start.turn, text: "", isStreaming: true, isTruncated: false)))
            }
            return
        }
        let parentIndex = start.parent.flatMap { workIndex(containing: $0) }
        // It belongs to work whose beginning is not held, and shows once that is.
        if hasEarlier, parentIndex == nil, start.parent != nil || !joinedTurns.contains(start.turn) { return }
        let current = latestWorkIndex(start.turn).flatMap { index in
            if case .work(let group) = logged[index], group.isCurrent { index } else { nil }
        }
        // Named by its first item, which is the same however much of the log is held.
        let groupIndex = parentIndex ?? current ?? addGroup(id: "\(start.turn):\(start.item)", turn: start.turn)
        guard case .work(var group) = logged[groupIndex],
              !group.items.contains(where: { $0.id == start.item }) else { return }
        group.items.append(ConversationItemRow(
            id: start.item, kind: start.kind, tool: start.tool, parent: start.parent, headline: start.headline))
        if start.kind == .tool { group.toolCalls += 1 }
        group.isRunning = true
        group.headline = start.headline
        logged[groupIndex] = .work(group)
    }

    private mutating func completeItem(_ completion: ConversationItemCompletion) {
        if details[completion.item] != nil { staleDetails.insert(completion.item) }
        if let index = index(of: "answer:\(completion.item)"), case .answer(var answer) = logged[index] {
            if let text = completion.text { answer.text = text }
            answer.isStreaming = false
            answer.isTruncated = completion.truncated ?? false
            logged[index] = .answer(answer)
            return
        }
        updateGroup(containing: completion.item) { group, row in
            group.items[row].status = completion.status
            group.items[row].headline = completion.headline
            group.items[row].durationMs = completion.durationMs
            if group.isRunning { group.refreshActivity() }
        }
    }

    private mutating func completeTurn(_ result: ConversationTurnResult) {
        for index in logged.indices {
            if case .answer(var answer) = logged[index], answer.turn == result.turn, answer.isStreaming {
                answer.isStreaming = false
                logged[index] = .answer(answer)
            }
        }
        var groups = logged.indices.filter { index in
            if case .work(let group) = logged[index] { return group.turn == result.turn }
            return false
        }
        // With its beginning not held, the turn may have had more than this.
        let isWhole = !hasEarlier || startedTurns.contains(result.turn)
        if groups.isEmpty, isWhole, result.status != .completed {
            let index = logged.firstIndex {
                if case .answer(let answer) = $0 { return answer.turn == result.turn }
                return false
            } ?? logged.count
            logged.insert(.work(ConversationWorkGroup(
                id: result.turn, turn: result.turn, isRunning: false, toolCalls: 0, items: [])), at: index)
            groups.append(index)
        }
        for index in groups {
            guard case .work(var group) = logged[index] else { continue }
            group.isRunning = false
            group.headline = nil
            group.isCurrent = index == groups.last
            if group.isCurrent { group.status = result.status }
            // Turn totals would overstate the work between messages.
            if groups.count <= 1, isWhole {
                group.durationMs = result.durationMs
                group.toolCalls = result.toolCalls ?? group.toolCalls
            } else if group.isCurrent {
                group.turnDurationMs = result.durationMs
            }
            if group.items.isEmpty, group.toolCalls == 0, result.status == .completed {
                logged.remove(at: index)
            } else {
                logged[index] = .work(group)
            }
        }
    }
}
