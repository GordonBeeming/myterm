import Foundation

public enum ConversationProtocol {
    public static let version = 1
    public static let maximumPayloadLength = 65_536
    public static let partThreshold = 60_000
    public static let maximumJoinedLength = 1_048_576
    public static let maximumHistoryLimit = 256
    /// How much of a conversation is loaded when it opens.
    public static let latestEvents = 1024
}

/// Optional abilities a server lists in its hello. An older server lists none.
public enum ConversationFeature {
    public static let catalogue = "catalogue"
    public static let end = "end"
    public static let images = "images"
    public static let promptGroups = "promptGroups"
    public static let steer = "steer"
    public static let stopBackground = "stopBackground"
}

public enum ConversationRequestKind: UInt8, Sendable, CaseIterable {
    case hello = 24, list, watchList, create, subscribe, history, itemDetail, send, answer
    case interrupt, setModel, setReasoning, archive, options, folders, unsubscribe, setPermissions, catalogue, steer
}

public enum ConversationReplyKind: UInt8, Sendable, CaseIterable {
    case helloOk = 0xA0, ok, error, event, part, listUpdate
}

// MARK: - Open enumerations

/// A string enumeration that a newer peer may extend. Unknown values are kept, never a decode failure.
public protocol ConversationStringValue: Codable, Hashable, Sendable {
    init(_ value: String)
    var value: String { get }
}

extension ConversationStringValue {
    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public enum ConversationAgent: ConversationStringValue {
    case claude, codex, grok, scripted
    case other(String)

    public init(_ value: String) {
        switch value {
        case "claude": self = .claude
        case "codex": self = .codex
        case "grok": self = .grok
        case "scripted": self = .scripted
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .grok: "grok"
        case .scripted: "scripted"
        case .other(let value): value
        }
    }
}

public enum ConversationClientKind: ConversationStringValue {
    case mac, iphone, ipad, test
    /// MyTerm itself, speaking to an agent on the person's behalf.
    case server
    case other(String)

    public init(_ value: String) {
        switch value {
        case "mac": self = .mac
        case "iphone": self = .iphone
        case "ipad": self = .ipad
        case "test": self = .test
        case "server": self = .server
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .mac: "mac"
        case .iphone: "iphone"
        case .ipad: "ipad"
        case .test: "test"
        case .server: "server"
        case .other(let value): value
        }
    }
}

public enum ConversationPermissions: ConversationStringValue {
    case ask, plan, skip
    /// No sandbox and no prompts. Only offered where the server's owner has allowed it.
    case full
    case other(String)

    public init(_ value: String) {
        switch value {
        case "ask": self = .ask
        case "plan": self = .plan
        case "skip": self = .skip
        case "full": self = .full
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .ask: "ask"
        case .plan: "plan"
        case .skip: "skip"
        case .full: "full"
        case .other(let value): value
        }
    }
}

public enum ConversationStateKind: ConversationStringValue {
    case working, waiting, idle
    case other(String)

    public init(_ value: String) {
        switch value {
        case "working": self = .working
        case "waiting": self = .waiting
        case "idle": self = .idle
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .working: "working"
        case .waiting: "waiting"
        case .idle: "idle"
        case .other(let value): value
        }
    }
}

public enum ConversationWaitingFor: ConversationStringValue {
    case permission, question, review, message
    case other(String)

    public init(_ value: String) {
        switch value {
        case "permission": self = .permission
        case "question": self = .question
        case "review": self = .review
        case "message": self = .message
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .permission: "permission"
        case .question: "question"
        case .review: "review"
        case .message: "message"
        case .other(let value): value
        }
    }
}

public enum ConversationBackgroundKind: ConversationStringValue {
    case command, agent
    case other(String)

    public init(_ value: String) {
        switch value {
        case "command": self = .command
        case "agent": self = .agent
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .command: "command"
        case .agent: "agent"
        case .other(let value): value
        }
    }
}

// MARK: - Shared shapes

/// A command or subagent the agent has running that its turn does not wait for.
public struct ConversationBackgroundTask: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var kind: ConversationBackgroundKind
    public var title: String
    /// Milliseconds since 1970.
    public var startedAt: Int64?

    public init(id: String, kind: ConversationBackgroundKind, title: String, startedAt: Int64? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.startedAt = startedAt
    }

    public var startDate: Date? { startedAt.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
}

public struct ConversationState: Codable, Hashable, Sendable {
    public var kind: ConversationStateKind
    public var waitingFor: ConversationWaitingFor?
    public var headline: String?
    /// Empty from a server that does not say.
    public var background: [ConversationBackgroundTask]

    public init(kind: ConversationStateKind, waitingFor: ConversationWaitingFor? = nil, headline: String? = nil,
                background: [ConversationBackgroundTask] = []) {
        self.kind = kind
        self.waitingFor = waitingFor
        self.headline = headline
        self.background = background
    }

    private enum CodingKeys: String, CodingKey { case kind, waitingFor, headline, background }

    /// The server has no other field for having given up, so the app matches on its words.
    public static let couldNotResumeHeadline = "The agent could not be resumed"

    /// The server gave up restarting the agent, and stays so until the person writes to it.
    public var couldNotResume: Bool {
        kind == .waiting && waitingFor == .message && headline == Self.couldNotResumeHeadline
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        kind = try values.decode(ConversationStateKind.self, forKey: .kind)
        waitingFor = try values.decodeIfPresent(ConversationWaitingFor.self, forKey: .waitingFor)
        headline = try values.decodeIfPresent(String.self, forKey: .headline)
        background = try values.decodeIfPresent([ConversationBackgroundTask].self, forKey: .background) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(kind, forKey: .kind)
        try values.encodeIfPresent(waitingFor, forKey: .waitingFor)
        try values.encodeIfPresent(headline, forKey: .headline)
        if !background.isEmpty { try values.encode(background, forKey: .background) }
    }

    /// A turn is in flight, whether it is running or stopped on the person.
    public var isInTurn: Bool {
        switch kind {
        case .working: true
        case .waiting: waitingFor != .message
        case .idle, .other: false
        }
    }

    /// The agent is doing something that ending the conversation would stop.
    public var isRunning: Bool { isInTurn || !background.isEmpty }

    /// Between turns, with work the agent started still running.
    public var worksInBackground: Bool {
        !background.isEmpty && (kind == .idle || kind == .waiting && waitingFor == .message)
    }

    public static let idle = ConversationState(kind: .idle)

    /// True when the agent is held up until someone acts. A finished turn waiting for the next
    /// message holds nothing up; a reason this build does not know may be a newer kind of block.
    public var needsPerson: Bool {
        kind == .waiting && waitingFor != .message
    }
}

public struct ConversationSummary: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var agent: ConversationAgent
    public var profile: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: ConversationPermissions
    public var baseFolder: String
    public var folder: String
    public var state: ConversationState
    public var updatedAt: String
    public var archived: Bool
    /// The absolute folder the conversation was created for. Older servers do not send it.
    public var startFolder: String?
    /// The version of an earlier host that still has this conversation, where that is known.
    public var heldBy: String?
    /// Why an earlier host still has it. Nil for a conversation the current one has.
    public var staying: String?

    public init(id: String, title: String, agent: ConversationAgent, profile: String? = nil,
                model: String? = nil, reasoning: String? = nil, permissions: ConversationPermissions = .ask,
                baseFolder: String, folder: String, state: ConversationState = .idle,
                updatedAt: String, archived: Bool = false, startFolder: String? = nil,
                heldBy: String? = nil, staying: String? = nil) {
        self.id = id
        self.title = title
        self.agent = agent
        self.profile = profile
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.baseFolder = baseFolder
        self.folder = folder
        self.state = state
        self.updatedAt = updatedAt
        self.archived = archived
        self.startFolder = startFolder
        self.heldBy = heldBy
        self.staying = staying
    }

    /// Whether this is one of `folder`'s own conversations: exactly that folder, not one below it.
    public func belongs(toFolder folder: String) -> Bool {
        Self.comparablePath(startFolder ?? baseFolder) == Self.comparablePath(folder)
    }

    /// Compares by spelling alone, because the paths are the server's and may not exist here.
    private static func comparablePath(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        // macOS reaches these three through links into /private.
        if parts.count > 1, parts[0] == "private", ["tmp", "var", "etc"].contains(parts[1]) {
            parts.removeFirst()
        }
        return "/" + parts.joined(separator: "/")
    }

    public var updatedDate: Date? {
        (try? Date(updatedAt, strategy: .iso8601))
            ?? (try? Date(updatedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }
}

public struct ConversationAuthor: Codable, Hashable, Sendable {
    public var clientId: String
    public var name: String
    public var kind: ConversationClientKind
    public var account: String?

    public init(clientId: String, name: String, kind: ConversationClientKind, account: String? = nil) {
        self.clientId = clientId
        self.name = name
        self.kind = kind
        self.account = account
    }
}

/// What this client calls itself in the hello. The server, not the client, assigns the client id.
public struct ConversationClientInfo: Codable, Hashable, Sendable {
    public var name: String
    public var kind: ConversationClientKind

    public init(name: String, kind: ConversationClientKind) {
        self.name = name
        self.kind = kind
    }
}

public struct ConversationAgentInfo: Codable, Hashable, Sendable {
    public var agent: ConversationAgent
    public var available: Bool
    public var version: String?
    public var problem: String?

    public init(agent: ConversationAgent, available: Bool, version: String? = nil, problem: String? = nil) {
        self.agent = agent
        self.available = available
        self.version = version
        self.problem = problem
    }

    private enum CodingKeys: String, CodingKey {
        case agent, available, version, problem
    }

    public init(from decoder: Decoder) throws {
        if let name = try? decoder.singleValueContainer().decode(String.self) {
            self.init(agent: ConversationAgent(name), available: true)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try container.decode(ConversationAgent.self, forKey: .agent),
            available: try container.decodeIfPresent(Bool.self, forKey: .available) ?? true,
            version: try container.decodeIfPresent(String.self, forKey: .version),
            problem: try container.decodeIfPresent(String.self, forKey: .problem)
        )
    }
}

// MARK: - Errors

public enum ConversationErrorCode: ConversationStringValue {
    case unsupported, notFound, invalid, disabled, agentUnavailable, resolved, tooLarge, busy, internalError
    case other(String)

    public init(_ value: String) {
        switch value {
        case "unsupported": self = .unsupported
        case "notFound": self = .notFound
        case "invalid": self = .invalid
        case "disabled": self = .disabled
        case "agentUnavailable": self = .agentUnavailable
        case "resolved": self = .resolved
        case "tooLarge": self = .tooLarge
        case "busy": self = .busy
        case "internal": self = .internalError
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .unsupported: "unsupported"
        case .notFound: "notFound"
        case .invalid: "invalid"
        case .disabled: "disabled"
        case .agentUnavailable: "agentUnavailable"
        case .resolved: "resolved"
        case .tooLarge: "tooLarge"
        case .busy: "busy"
        case .internalError: "internal"
        case .other(let value): value
        }
    }
}

public struct ConversationErrorReply: Codable, Hashable, Sendable {
    public var id: String?
    public var code: ConversationErrorCode
    public var message: String
    /// Set on a notice about a conversation that answers no request.
    public var conversation: String?

    public init(id: String?, code: ConversationErrorCode, message: String, conversation: String? = nil) {
        self.id = id
        self.code = code
        self.message = message
        self.conversation = conversation
    }
}

// MARK: - Requests

/// A request body. The id is added when the frame is encoded, so a body cannot carry a stale one.
public protocol ConversationRequestBody: Codable, Sendable {
    static var kind: ConversationRequestKind { get }
}

public enum ConversationRequest {
    public struct Hello: ConversationRequestBody {
        public static let kind = ConversationRequestKind.hello
        public var `protocol`: Int
        public var client: ConversationClientInfo

        public init(client: ConversationClientInfo, protocol version: Int = ConversationProtocol.version) {
            self.protocol = version
            self.client = client
        }
    }

    public struct List: ConversationRequestBody {
        public static let kind = ConversationRequestKind.list
        public init() {}
    }

    public struct WatchList: ConversationRequestBody {
        public static let kind = ConversationRequestKind.watchList
        public var on: Bool
        public init(on: Bool) { self.on = on }
    }

    public struct Create: ConversationRequestBody, Hashable {
        public static let kind = ConversationRequestKind.create
        public var agent: ConversationAgent
        public var baseFolder: String
        public var folder: String
        public var title: String?
        public var model: String?
        public var reasoning: String?
        public var permissions: ConversationPermissions?
        public var profile: String?
        public var worktree: Bool?

        public init(agent: ConversationAgent, baseFolder: String, folder: String, title: String? = nil,
                    model: String? = nil, reasoning: String? = nil, permissions: ConversationPermissions? = nil,
                    profile: String? = nil, worktree: Bool? = nil) {
            self.agent = agent
            self.baseFolder = baseFolder
            self.folder = folder
            self.title = title
            self.model = model
            self.reasoning = reasoning
            self.permissions = permissions
            self.profile = profile
            self.worktree = worktree
        }
    }

    public struct Subscribe: ConversationRequestBody {
        public static let kind = ConversationRequestKind.subscribe
        public var conversation: String
        public var after: Int
        /// At most this many of the newest events instead. Older servers send those after `after`.
        public var latest: Int?
        public init(conversation: String, after: Int, latest: Int? = nil) {
            self.conversation = conversation
            self.after = after
            self.latest = latest
        }
    }

    public struct History: ConversationRequestBody {
        public static let kind = ConversationRequestKind.history
        public var conversation: String
        public var before: Int
        public var limit: Int
        public init(conversation: String, before: Int, limit: Int = ConversationProtocol.maximumHistoryLimit) {
            self.conversation = conversation
            self.before = before
            self.limit = limit
        }
    }

    public struct ItemDetail: ConversationRequestBody {
        public static let kind = ConversationRequestKind.itemDetail
        public var conversation: String
        public var item: String
        public var raw: Bool
        public init(conversation: String, item: String, raw: Bool) {
            self.conversation = conversation
            self.item = item
            self.raw = raw
        }
    }

    public struct Send: ConversationRequestBody {
        public static let kind = ConversationRequestKind.send
        public var conversation: String
        public var text: String
        public var images: [ConversationImage]?
        /// Into the turn that is running, with everything queued ahead of it. nil waits its turn.
        public var steer: Bool?
        public init(conversation: String, text: String, images: [ConversationImage]? = nil, steer: Bool? = nil) {
            self.conversation = conversation
            self.text = text
            self.images = images
            self.steer = steer
        }
    }

    /// Puts a queued message, and everything queued ahead of it, into the running turn.
    public struct Steer: ConversationRequestBody {
        public static let kind = ConversationRequestKind.steer
        public var conversation: String
        public var message: String
        public init(conversation: String, message: String) {
            self.conversation = conversation
            self.message = message
        }
    }

    public struct Answer: ConversationRequestBody {
        public static let kind = ConversationRequestKind.answer
        public var conversation: String
        public var prompt: String
        public var decision: ConversationDecision
        public init(conversation: String, prompt: String, decision: ConversationDecision) {
            self.conversation = conversation
            self.prompt = prompt
            self.decision = decision
        }
    }

    public struct Interrupt: ConversationRequestBody {
        public static let kind = ConversationRequestKind.interrupt
        public var conversation: String
        /// Stops what runs in the background instead of the turn.
        public var background: Bool?
        /// Ends the agent and all it runs. An older server only interrupts the turn.
        public var end: Bool?
        public init(conversation: String, background: Bool? = nil, end: Bool? = nil) {
            self.conversation = conversation
            self.background = background
            self.end = end
        }
    }

    public struct SetModel: ConversationRequestBody {
        public static let kind = ConversationRequestKind.setModel
        public var conversation: String
        public var model: String
        public init(conversation: String, model: String) {
            self.conversation = conversation
            self.model = model
        }
    }

    public struct SetReasoning: ConversationRequestBody {
        public static let kind = ConversationRequestKind.setReasoning
        public var conversation: String
        public var reasoning: String
        public init(conversation: String, reasoning: String) {
            self.conversation = conversation
            self.reasoning = reasoning
        }
    }

    public struct SetPermissions: ConversationRequestBody {
        public static let kind = ConversationRequestKind.setPermissions
        public var conversation: String
        public var permissions: ConversationPermissions
        public init(conversation: String, permissions: ConversationPermissions) {
            self.conversation = conversation
            self.permissions = permissions
        }
    }

    public struct Archive: ConversationRequestBody {
        public static let kind = ConversationRequestKind.archive
        public var conversation: String
        public init(conversation: String) { self.conversation = conversation }
    }

    public struct Options: ConversationRequestBody {
        public static let kind = ConversationRequestKind.options
        public var agent: ConversationAgent?
        public var baseFolder: String
        public var project: String?
        /// What this client's settings come to, for the setup script to start from.
        public var starting: ConversationStartingChoices?
        /// Asks for every profile the script knows, whatever the folder, as a settings screen needs.
        public var allProfiles: Bool

        public init(agent: ConversationAgent? = nil, baseFolder: String, project: String? = nil,
                    starting: ConversationStartingChoices? = nil, allProfiles: Bool = false) {
            self.agent = agent
            self.baseFolder = baseFolder
            self.project = project
            self.starting = starting
            self.allProfiles = allProfiles
        }

        private enum CodingKeys: String, CodingKey {
            case agent, baseFolder, project, starting, allProfiles
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                agent: try container.decodeIfPresent(ConversationAgent.self, forKey: .agent),
                baseFolder: try container.decode(String.self, forKey: .baseFolder),
                project: try container.decodeIfPresent(String.self, forKey: .project),
                starting: try container.decodeIfPresent(ConversationStartingChoices.self, forKey: .starting),
                allProfiles: try container.decodeIfPresent(Bool.self, forKey: .allProfiles) ?? false)
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(agent, forKey: .agent)
            try container.encode(baseFolder, forKey: .baseFolder)
            try container.encodeIfPresent(project, forKey: .project)
            if let starting, starting != ConversationStartingChoices() {
                try container.encode(starting, forKey: .starting)
            }
            if allProfiles { try container.encode(true, forKey: .allProfiles) }
        }
    }

    public struct Folders: ConversationRequestBody {
        public static let kind = ConversationRequestKind.folders
        public var path: String
        public var filter: String?
        public init(path: String, filter: String? = nil) {
            self.path = path
            self.filter = filter
        }
    }

    public struct Unsubscribe: ConversationRequestBody {
        public static let kind = ConversationRequestKind.unsubscribe
        public var conversation: String
        public init(conversation: String) { self.conversation = conversation }
    }

    /// Names either a started conversation, or the agent and folder a new one would use.
    public struct Catalogue: ConversationRequestBody {
        public static let kind = ConversationRequestKind.catalogue
        public var conversation: String?
        public var agent: ConversationAgent?
        public var baseFolder: String?
        public var project: String?
        /// The profile a new conversation would start on, whose login may offer other things.
        public var profile: String?
        /// Skips what the server has cached.
        public var refresh: Bool?

        public init(conversation: String, refresh: Bool = false) {
            self.conversation = conversation
            self.refresh = refresh ? true : nil
        }

        public init(agent: ConversationAgent, baseFolder: String, project: String? = nil,
                    profile: String? = nil, refresh: Bool = false) {
            self.agent = agent
            self.baseFolder = baseFolder
            self.project = project
            self.profile = profile
            self.refresh = refresh ? true : nil
        }
    }
}

/// The choices a new conversation would start on from the client's settings alone.
public struct ConversationStartingChoices: Codable, Hashable, Sendable {
    public var profile: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: ConversationPermissions?
    public var worktree: Bool?

    public init(profile: String? = nil, model: String? = nil, reasoning: String? = nil,
                permissions: ConversationPermissions? = nil, worktree: Bool? = nil) {
        self.profile = profile
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.worktree = worktree
    }
}

/// The answer to a prompt: a permission decision or the chosen options of a question.
public enum ConversationDecision: Codable, Hashable, Sendable {
    public enum Choice: String, Codable, Sendable {
        case allow, allowSession, deny
    }

    case permission(Choice, message: String? = nil)
    /// `notes` is keyed by option id and only covers chosen options.
    case question(choices: [String], text: String? = nil, notes: [String: String]? = nil)

    private enum CodingKeys: String, CodingKey {
        case choice, message, choices, text, notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let choice = try container.decodeIfPresent(Choice.self, forKey: .choice) {
            self = .permission(choice, message: try container.decodeIfPresent(String.self, forKey: .message))
        } else {
            self = .question(
                choices: try container.decode([String].self, forKey: .choices),
                text: try container.decodeIfPresent(String.self, forKey: .text),
                notes: try container.decodeIfPresent([String: String].self, forKey: .notes)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .permission(let choice, let message):
            try container.encode(choice, forKey: .choice)
            try container.encodeIfPresent(message, forKey: .message)
        case .question(let choices, let text, let notes):
            try container.encode(choices, forKey: .choices)
            try container.encodeIfPresent(text, forKey: .text)
            if let notes, !notes.isEmpty { try container.encode(notes, forKey: .notes) }
        }
    }
}

// MARK: - Replies

public struct ConversationHelloReply: Codable, Sendable {
    public var id: String
    public var `protocol`: Int
    public var agents: [ConversationAgentInfo]
    public var features: [String]
    /// What the relay route in between says it carries. A direct connection has no route.
    public var routeFeatures: [String]?
    /// Every `clientId` the server writes for this client. Empty from a server that does not say.
    public var clientIds: [String]

    public init(id: String, protocol version: Int, agents: [ConversationAgentInfo], features: [String] = [],
                routeFeatures: [String]? = nil, clientIds: [String] = []) {
        self.id = id
        self.protocol = version
        self.agents = agents
        self.features = features
        self.routeFeatures = routeFeatures
        self.clientIds = clientIds
    }

    private enum CodingKeys: String, CodingKey {
        case id, `protocol`, agents, features, routeFeatures, clientIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try container.decode(String.self, forKey: .id),
            protocol: try container.decode(Int.self, forKey: .protocol),
            agents: try container.decode([ConversationAgentInfo].self, forKey: .agents),
            features: try container.decodeIfPresent([String].self, forKey: .features) ?? [],
            routeFeatures: try container.decodeIfPresent([String].self, forKey: .routeFeatures),
            clientIds: try container.decodeIfPresent([String].self, forKey: .clientIds) ?? [])
    }
}

public struct ConversationOkReply<Result: Codable & Sendable>: Codable, Sendable {
    public var id: String
    public var result: Result

    public init(id: String, result: Result) {
        self.id = id
        self.result = result
    }
}

public struct ConversationEmptyResult: Codable, Hashable, Sendable {
    public init() {}
}

public struct ConversationListResult: Codable, Sendable {
    public var conversations: [ConversationSummary]
    /// True when the server has more conversations than it sent.
    public var truncated: Bool?

    public init(conversations: [ConversationSummary], truncated: Bool? = nil) {
        self.conversations = conversations
        self.truncated = truncated
    }
}

public struct ConversationCreateResult: Codable, Sendable {
    public var summary: ConversationSummary
    public init(summary: ConversationSummary) { self.summary = summary }
}

/// The result of both subscribe and history.
public struct ConversationPage: Codable, Sendable {
    public var events: [ConversationSequencedEvent]
    public var head: Int
    public var live: Bool
    /// The events before these that they depend on. On a reply to `subscribe`, its presence says
    /// that these are the newest events.
    public var context: [ConversationSequencedEvent]?

    public init(events: [ConversationSequencedEvent], head: Int, live: Bool,
                context: [ConversationSequencedEvent]? = nil) {
        self.events = events
        self.head = head
        self.live = live
        self.context = context
    }
}

public struct ConversationItemDetailResult: Codable, Hashable, Sendable {
    public var item: String
    public var input: ConversationJSON?
    public var output: ConversationJSON?
    public var text: String?
    public var truncated: Bool

    public init(item: String, input: ConversationJSON? = nil, output: ConversationJSON? = nil,
                text: String? = nil, truncated: Bool = false) {
        self.item = item
        self.input = input
        self.output = output
        self.text = text
        self.truncated = truncated
    }
}

public struct ConversationSendResult: Codable, Sendable {
    public var messageId: String
    public init(messageId: String) { self.messageId = messageId }
}

public struct ConversationChoice: Codable, Hashable, Sendable, Identifiable {
    public var id: String
    public var label: String
    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct ConversationOptionsResult: Codable, Hashable, Sendable {
    public struct Defaults: Codable, Hashable, Sendable {
        public var agent: ConversationAgent
        public var profile: String?
        public var model: String?
        public var reasoning: String?
        public var permissions: ConversationPermissions?
        public var worktree: Bool?

        public init(agent: ConversationAgent, profile: String? = nil, model: String? = nil,
                    reasoning: String? = nil, permissions: ConversationPermissions? = nil, worktree: Bool? = nil) {
            self.agent = agent
            self.profile = profile
            self.model = model
            self.reasoning = reasoning
            self.permissions = permissions
            self.worktree = worktree
        }
    }

    public var agents: [ConversationAgentInfo]
    public var profiles: [ConversationChoice]
    public var defaults: Defaults
    public var models: [ConversationChoice]
    public var reasonings: [String]
    /// The levels this server offers for the chosen agent. Older servers do not send it.
    public var permissions: [ConversationPermissions]?

    public var offeredPermissions: [ConversationPermissions] { permissions ?? [.ask, .plan, .skip] }

    public init(agents: [ConversationAgentInfo], profiles: [ConversationChoice], defaults: Defaults,
                models: [ConversationChoice], reasonings: [String], permissions: [ConversationPermissions]? = nil) {
        self.agents = agents
        self.profiles = profiles
        self.defaults = defaults
        self.models = models
        self.reasonings = reasonings
        self.permissions = permissions
    }
}

public struct ConversationFoldersResult: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var name: String
        public var isRepository: Bool
        public var branch: String?

        public init(name: String, isRepository: Bool, branch: String? = nil) {
            self.name = name
            self.isRepository = isRepository
            self.branch = branch
        }
    }

    public var path: String
    public var entries: [Entry]
    public var truncated: Bool

    public init(path: String, entries: [Entry], truncated: Bool) {
        self.path = path
        self.entries = entries
        self.truncated = truncated
    }
}

public struct ConversationEventPush: Codable, Sendable {
    public var conversation: String
    public var seq: Int?
    public var event: ConversationEvent
    /// When it happened. Older servers do not say, and nothing that is only live has one.
    public var at: Date?

    public init(conversation: String, seq: Int?, event: ConversationEvent, at: Date? = nil) {
        self.conversation = conversation
        self.seq = seq
        self.event = event
        self.at = at
    }

    private enum CodingKeys: String, CodingKey {
        case conversation, seq, event
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        conversation = try container.decode(String.self, forKey: .conversation)
        seq = try container.decodeIfPresent(Int.self, forKey: .seq)
        event = try ConversationEvent.tolerant(from: container.superDecoder(forKey: .event))
        at = ConversationEventTime.decode(from: try container.superDecoder(forKey: .event))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(conversation, forKey: .conversation)
        try container.encodeIfPresent(seq, forKey: .seq)
        try ConversationEventTime.encode(event, at: at, to: container.superEncoder(forKey: .event))
    }
}

public struct ConversationPart: Codable, Sendable {
    public var key: String
    public var index: Int
    public var count: Int
    public var kind: UInt8
    public var chunk: Data

    public init(key: String, index: Int, count: Int, kind: UInt8, chunk: Data) {
        self.key = key
        self.index = index
        self.count = count
        self.kind = kind
        self.chunk = chunk
    }
}

public struct ConversationListUpdate: Codable, Sendable {
    public var summary: ConversationSummary
    public init(summary: ConversationSummary) { self.summary = summary }
}
