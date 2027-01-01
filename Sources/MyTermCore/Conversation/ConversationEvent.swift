import Foundation

public enum ConversationDelivery: ConversationStringValue {
    /// `steering` is with the agent, which reads it at the next point its turn allows.
    case queued, steering, sending, delivered, undelivered, uncertain
    case other(String)

    public init(_ value: String) {
        switch value {
        case "queued": self = .queued
        case "steering": self = .steering
        case "sending": self = .sending
        case "delivered": self = .delivered
        case "undelivered": self = .undelivered
        case "uncertain": self = .uncertain
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .queued: "queued"
        case .steering: "steering"
        case .sending: "sending"
        case .delivered: "delivered"
        case .undelivered: "undelivered"
        case .uncertain: "uncertain"
        case .other(let value): value
        }
    }
}

public enum ConversationTurnStatus: ConversationStringValue {
    case completed, interrupted, failed
    case other(String)

    public init(_ value: String) {
        switch value {
        case "completed": self = .completed
        case "interrupted": self = .interrupted
        case "failed": self = .failed
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .completed: "completed"
        case .interrupted: "interrupted"
        case .failed: "failed"
        case .other(let value): value
        }
    }
}

public enum ConversationItemKind: ConversationStringValue {
    case text, thinking, tool, plan
    case other(String)

    public init(_ value: String) {
        switch value {
        case "text": self = .text
        case "thinking": self = .thinking
        case "tool": self = .tool
        case "plan": self = .plan
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .text: "text"
        case .thinking: "thinking"
        case .tool: "tool"
        case .plan: "plan"
        case .other(let value): value
        }
    }
}

public enum ConversationItemStatus: ConversationStringValue {
    case ok, error, denied
    case other(String)

    public init(_ value: String) {
        switch value {
        case "ok": self = .ok
        case "error": self = .error
        case "denied": self = .denied
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .ok: "ok"
        case .error: "error"
        case .denied: "denied"
        case .other(let value): value
        }
    }
}

public enum ConversationPromptKind: ConversationStringValue {
    case permission, question
    case other(String)

    public init(_ value: String) {
        switch value {
        case "permission": self = .permission
        case "question": self = .question
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .permission: "permission"
        case .question: "question"
        case .other(let value): value
        }
    }
}

public enum ConversationPromptOutcome: ConversationStringValue {
    case answered, cleared
    case other(String)

    public init(_ value: String) {
        switch value {
        case "answered": self = .answered
        case "cleared": self = .cleared
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .answered: "answered"
        case .cleared: "cleared"
        case .other(let value): value
        }
    }
}

public enum ConversationArtifactKind: ConversationStringValue {
    case pullRequest, issue, link, opened, file
    case other(String)

    public init(_ value: String) {
        switch value {
        case "pullRequest": self = .pullRequest
        case "issue": self = .issue
        case "link": self = .link
        case "opened": self = .opened
        case "file": self = .file
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .pullRequest: "pullRequest"
        case .issue: "issue"
        case .link: "link"
        case .opened: "opened"
        case .file: "file"
        case .other(let value): value
        }
    }
}

/// An image sent with a message, as a file on the server. The text refers to it as `[name]`.
public struct ConversationImage: Codable, Hashable, Sendable {
    public var name: String
    public var path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = path
    }
}

public struct ConversationUserMessage: Codable, Hashable, Sendable {
    public var message: String
    public var text: String
    public var images: [ConversationImage]?
    public var author: ConversationAuthor
    public var delivery: ConversationDelivery
    /// The id of the send request that made this message.
    public var request: String?

    public init(message: String, text: String, images: [ConversationImage]? = nil, author: ConversationAuthor,
                delivery: ConversationDelivery, request: String? = nil) {
        self.message = message
        self.text = text
        self.images = images
        self.author = author
        self.delivery = delivery
        self.request = request
    }
}

public struct ConversationTurnResult: Codable, Hashable, Sendable {
    public var turn: String
    public var status: ConversationTurnStatus
    public var durationMs: Int?
    public var toolCalls: Int?

    public init(turn: String, status: ConversationTurnStatus, durationMs: Int? = nil, toolCalls: Int? = nil) {
        self.turn = turn
        self.status = status
        self.durationMs = durationMs
        self.toolCalls = toolCalls
    }
}

public struct ConversationItemStart: Codable, Hashable, Sendable {
    public var item: String
    public var turn: String
    public var kind: ConversationItemKind
    public var headline: String
    public var tool: String?
    public var parent: String?

    public init(item: String, turn: String, kind: ConversationItemKind, headline: String,
                tool: String? = nil, parent: String? = nil) {
        self.item = item
        self.turn = turn
        self.kind = kind
        self.headline = headline
        self.tool = tool
        self.parent = parent
    }
}

public struct ConversationItemCompletion: Codable, Hashable, Sendable {
    public var item: String
    public var status: ConversationItemStatus
    public var headline: String
    public var durationMs: Int?
    public var text: String?
    public var truncated: Bool?

    public init(item: String, status: ConversationItemStatus, headline: String, durationMs: Int? = nil,
                text: String? = nil, truncated: Bool? = nil) {
        self.item = item
        self.status = status
        self.headline = headline
        self.durationMs = durationMs
        self.text = text
        self.truncated = truncated
    }
}

public struct ConversationPromptOption: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public var description: String?
    /// What choosing this would look like, when the agent offers it.
    public var preview: String?

    public init(id: String, label: String, description: String? = nil, preview: String? = nil) {
        self.id = id
        self.label = label
        self.description = description
        self.preview = preview
    }
}

public struct ConversationPrompt: Codable, Hashable, Sendable {
    public var prompt: String
    public var turn: String
    public var kind: ConversationPromptKind
    public var title: String
    public var detail: String?
    /// How `detail` is written: `markdown` for prose such as a plan. Absent for text to show as it is.
    public var detailFormat: String?
    public var command: String?
    public var options: [ConversationPromptOption]
    public var multi: Bool?
    public var blocking: Bool
    /// Shared by every question the agent asked in one go, with this one's place among them.
    public var group: String?
    public var index: Int?
    public var count: Int?

    public init(prompt: String, turn: String, kind: ConversationPromptKind, title: String, detail: String? = nil,
                detailFormat: String? = nil, command: String? = nil, options: [ConversationPromptOption], multi: Bool? = nil, blocking: Bool,
                group: String? = nil, index: Int? = nil, count: Int? = nil) {
        self.prompt = prompt
        self.turn = turn
        self.kind = kind
        self.title = title
        self.detail = detail
        self.detailFormat = detailFormat
        self.command = command
        self.options = options
        self.multi = multi
        self.blocking = blocking
        self.group = group
        self.index = index
        self.count = count
    }

    public var isDetailMarkdown: Bool { detailFormat == "markdown" }
}

public struct ConversationPromptResolution: Codable, Hashable, Sendable {
    public var prompt: String
    public var outcome: ConversationPromptOutcome
    public var by: ConversationAuthor?
    public var choices: [String]?
    public var label: String?

    public init(prompt: String, outcome: ConversationPromptOutcome, by: ConversationAuthor? = nil,
                choices: [String]? = nil, label: String? = nil) {
        self.prompt = prompt
        self.outcome = outcome
        self.by = by
        self.choices = choices
        self.label = label
    }
}

public struct ConversationArtifact: Codable, Hashable, Sendable, Identifiable {
    public var artifact: String
    public var kind: ConversationArtifactKind
    public var url: String
    public var title: String?
    public var sourceItem: String?
    public var sourceMessage: String?
    /// For a file: its absolute path on the server.
    public var path: String?
    public var name: String?

    public var id: String { artifact }

    public init(artifact: String, kind: ConversationArtifactKind, url: String, title: String? = nil,
                sourceItem: String? = nil, sourceMessage: String? = nil, path: String? = nil,
                name: String? = nil) {
        self.artifact = artifact
        self.kind = kind
        self.url = url
        self.title = title
        self.sourceItem = sourceItem
        self.sourceMessage = sourceMessage
        self.path = path
        self.name = name
    }

    private enum CodingKeys: String, CodingKey {
        case artifact, kind, url, title, sourceItem, sourceMessage, path, name
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let path = try container.decodeIfPresent(String.self, forKey: .path)
        // A file is named by its path, so it may arrive with no address of its own.
        let url = try container.decodeIfPresent(String.self, forKey: .url)
            ?? path.map { URL(filePath: $0, directoryHint: .notDirectory).absoluteString }
        self.init(
            artifact: try container.decode(String.self, forKey: .artifact),
            kind: try container.decode(ConversationArtifactKind.self, forKey: .kind),
            url: url ?? "",
            title: try container.decodeIfPresent(String.self, forKey: .title),
            sourceItem: try container.decodeIfPresent(String.self, forKey: .sourceItem),
            sourceMessage: try container.decodeIfPresent(String.self, forKey: .sourceMessage),
            path: path,
            name: try container.decodeIfPresent(String.self, forKey: .name))
    }
}

public struct ConversationOpenRequest: Codable, Hashable, Sendable {
    public var open: String
    public var url: String
    public var turn: String?

    public init(open: String, url: String, turn: String? = nil) {
        self.open = open
        self.url = url
        self.turn = turn
    }
}

/// The status strip's content. A `status.changed` event carries all of it, so an absent field is gone.
public struct ConversationStatus: Codable, Hashable, Sendable {
    public var contextUsed: Int?
    public var contextWindow: Int?
    public var repository: String?
    public var worktree: String?
    public var branch: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: ConversationPermissions?
    public var usageLimit: ConversationJSON?
    /// The working folder, which a setup script can move after the first send.
    public var folder: String?

    public init(contextUsed: Int? = nil, contextWindow: Int? = nil, repository: String? = nil,
                worktree: String? = nil, branch: String? = nil, model: String? = nil, reasoning: String? = nil,
                permissions: ConversationPermissions? = nil, usageLimit: ConversationJSON? = nil,
                folder: String? = nil) {
        self.contextUsed = contextUsed
        self.contextWindow = contextWindow
        self.repository = repository
        self.worktree = worktree
        self.branch = branch
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.usageLimit = usageLimit
        self.folder = folder
    }
}

public struct ConversationSettingsChange: Codable, Hashable, Sendable {
    public var model: String?
    public var reasoning: String?
    public var permissions: ConversationPermissions?
    public var by: ConversationAuthor

    public init(model: String? = nil, reasoning: String? = nil, permissions: ConversationPermissions? = nil,
                by: ConversationAuthor) {
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.by = by
    }
}

public struct ConversationFailure: Codable, Hashable, Sendable {
    public var message: String
    public var code: String?

    public init(message: String, code: String? = nil) {
        self.message = message
        self.code = code
    }
}

public enum ConversationEvent: Codable, Hashable, Sendable {
    case created(ConversationSummary)
    case agentSession(sessionId: String)
    case userMessage(ConversationUserMessage)
    case messageDelivery(message: String, delivery: ConversationDelivery)
    case turnStarted(turn: String)
    case turnCompleted(ConversationTurnResult)
    case itemStarted(ConversationItemStart)
    case itemCompleted(ConversationItemCompletion)
    case promptRequested(ConversationPrompt)
    case promptResolved(ConversationPromptResolution)
    case artifactAdded(ConversationArtifact)
    case openRequested(ConversationOpenRequest)
    case statusChanged(ConversationStatus)
    case stateChanged(ConversationState)
    case settingsChanged(ConversationSettingsChange)
    case failure(ConversationFailure)
    case itemDelta(item: String, offset: Int, text: String)
    case itemHeadline(item: String, headline: String)
    case unknown(type: String, raw: ConversationJSON)

    public var type: String {
        switch self {
        case .created: "conversation.created"
        case .agentSession: "agent.session"
        case .userMessage: "message.user"
        case .messageDelivery: "message.delivery"
        case .turnStarted: "turn.started"
        case .turnCompleted: "turn.completed"
        case .itemStarted: "item.started"
        case .itemCompleted: "item.completed"
        case .promptRequested: "prompt.requested"
        case .promptResolved: "prompt.resolved"
        case .artifactAdded: "artifact.added"
        case .openRequested: "open.requested"
        case .statusChanged: "status.changed"
        case .stateChanged: "state.changed"
        case .settingsChanged: "settings.changed"
        case .failure: "error"
        case .itemDelta: "item.delta"
        case .itemHeadline: "item.headline"
        case .unknown(let type, _): type
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, summary, sessionId, message, delivery, turn, status, state, item, offset, text, headline
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        func string(_ key: CodingKeys) throws -> String { try container.decode(String.self, forKey: key) }
        switch type {
        case "conversation.created":
            self = .created(try container.decode(ConversationSummary.self, forKey: .summary))
        case "agent.session":
            self = .agentSession(sessionId: try string(.sessionId))
        case "message.user":
            self = .userMessage(try ConversationUserMessage(from: decoder))
        case "message.delivery":
            self = .messageDelivery(message: try string(.message),
                                    delivery: try container.decode(ConversationDelivery.self, forKey: .delivery))
        case "turn.started":
            self = .turnStarted(turn: try string(.turn))
        case "turn.completed":
            self = .turnCompleted(try ConversationTurnResult(from: decoder))
        case "item.started":
            self = .itemStarted(try ConversationItemStart(from: decoder))
        case "item.completed":
            self = .itemCompleted(try ConversationItemCompletion(from: decoder))
        case "prompt.requested":
            self = .promptRequested(try ConversationPrompt(from: decoder))
        case "prompt.resolved":
            self = .promptResolved(try ConversationPromptResolution(from: decoder))
        case "artifact.added":
            self = .artifactAdded(try ConversationArtifact(from: decoder))
        case "open.requested":
            self = .openRequested(try ConversationOpenRequest(from: decoder))
        case "status.changed":
            self = .statusChanged(try container.decode(ConversationStatus.self, forKey: .status))
        case "state.changed":
            self = .stateChanged(try container.decode(ConversationState.self, forKey: .state))
        case "settings.changed":
            self = .settingsChanged(try ConversationSettingsChange(from: decoder))
        case "error":
            self = .failure(try ConversationFailure(from: decoder))
        case "item.delta":
            self = .itemDelta(item: try string(.item),
                              offset: try container.decode(Int.self, forKey: .offset),
                              text: try string(.text))
        case "item.headline":
            self = .itemHeadline(item: try string(.item), headline: try string(.headline))
        default:
            self = .unknown(type: type, raw: try ConversationJSON(from: decoder))
        }
    }

    /// Decodes an event from a server. A known type this build cannot read becomes `unknown`:
    /// failing the whole page instead would stop catch-up at that sequence for good.
    static func tolerant(from decoder: Decoder) throws -> ConversationEvent {
        do {
            return try ConversationEvent(from: decoder)
        } catch {
            let raw = try ConversationJSON(from: decoder)
            guard let type = raw["type"]?.stringValue else { throw error }
            return .unknown(type: type, raw: raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case .unknown(_, let raw) = self {
            try raw.encode(to: encoder)
            return
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        switch self {
        case .created(let summary): try container.encode(summary, forKey: .summary)
        case .agentSession(let sessionId): try container.encode(sessionId, forKey: .sessionId)
        case .userMessage(let value): try value.encode(to: encoder)
        case .messageDelivery(let message, let delivery):
            try container.encode(message, forKey: .message)
            try container.encode(delivery, forKey: .delivery)
        case .turnStarted(let turn): try container.encode(turn, forKey: .turn)
        case .turnCompleted(let value): try value.encode(to: encoder)
        case .itemStarted(let value): try value.encode(to: encoder)
        case .itemCompleted(let value): try value.encode(to: encoder)
        case .promptRequested(let value): try value.encode(to: encoder)
        case .promptResolved(let value): try value.encode(to: encoder)
        case .artifactAdded(let value): try value.encode(to: encoder)
        case .openRequested(let value): try value.encode(to: encoder)
        case .statusChanged(let status): try container.encode(status, forKey: .status)
        case .stateChanged(let state): try container.encode(state, forKey: .state)
        case .settingsChanged(let value): try value.encode(to: encoder)
        case .failure(let value): try value.encode(to: encoder)
        case .itemDelta(let item, let offset, let text):
            try container.encode(item, forKey: .item)
            try container.encode(offset, forKey: .offset)
            try container.encode(text, forKey: .text)
        case .itemHeadline(let item, let headline):
            try container.encode(item, forKey: .item)
            try container.encode(headline, forKey: .headline)
        case .unknown: break
        }
    }
}

/// One line of the log: `{"seq", "event"}`.
public struct ConversationSequencedEvent: Codable, Hashable, Sendable {
    public var seq: Int
    public var event: ConversationEvent
    /// When it happened. Older servers do not say.
    public var at: Date?

    public init(seq: Int, event: ConversationEvent, at: Date? = nil) {
        self.seq = seq
        self.event = event
        self.at = at
    }

    private enum CodingKeys: String, CodingKey {
        case seq, event
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        seq = try container.decode(Int.self, forKey: .seq)
        event = try ConversationEvent.tolerant(from: container.superDecoder(forKey: .event))
        at = ConversationEventTime.decode(from: try container.superDecoder(forKey: .event))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(seq, forKey: .seq)
        try ConversationEventTime.encode(event, at: at, to: container.superEncoder(forKey: .event))
    }
}

/// The time the server puts inside each logged event, in milliseconds since 1970.
enum ConversationEventTime {
    private enum CodingKeys: String, CodingKey { case at }

    /// An unreadable time leaves the event itself readable.
    static func decode(from decoder: Decoder) -> Date? {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self),
              let milliseconds = try? container.decodeIfPresent(Int64.self, forKey: .at) else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    static func encode(_ event: ConversationEvent, at: Date?, to encoder: Encoder) throws {
        try event.encode(to: encoder)
        // An unknown event is kept whole, its time included.
        if case .unknown = event { return }
        guard let at else { return }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Int64((at.timeIntervalSince1970 * 1000).rounded()), forKey: .at)
    }
}
