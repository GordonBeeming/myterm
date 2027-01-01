import Foundation

/// What a client asks the local server to do about restarting itself. The server owns the wait
/// for busy agents, so a phone or a Mac asks the same way and neither has to stay connected.
public enum ServerRestartAction: String, Codable, Sendable {
    /// Restart once no agent is working or waiting for input.
    case whenIdle
    /// Restart now, whatever the agents are doing.
    case now
    /// Drop a restart that is waiting for agents. One already under way is not stopped.
    case cancel
    /// Report the restart state without changing it.
    case status
}

public enum ServerRestartState: String, Codable, Equatable, Sendable {
    case none, waiting, restarting
}

/// What a busy agent is doing, as the server sees it.
public enum ServerRestartActivity: String, Codable, Equatable, Sendable {
    case working, awaitingInput, unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// Where one conversation the new owner tried to resume has got to.
public enum ServerRestartResumeState: String, Codable, Equatable, Sendable {
    case waiting, resuming, waitingForNetwork, back, failed, unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// Why a resume failed.
public enum ServerRestartFailureReason: String, Codable, Equatable, Sendable {
    case noPrompt, noShellIntegration, paneBusy, folderMissing, wrongFolder, networkTimeout
    case launchFailed, agentFailed, cancelled, ended, stillRunning, unknown

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
    }
}

/// One agent that is holding a restart up.
public struct ServerRestartAgent: Codable, Equatable, Sendable {
    public let session: UUID
    public let activity: ServerRestartActivity
    /// How long it has been doing that.
    public let forSeconds: Int
    /// How long since its pane last printed anything.
    public let quietSeconds: Int
    /// Whether a resume command is saved for it.
    public let resumable: Bool

    public init(session: UUID, activity: ServerRestartActivity, forSeconds: Int, quietSeconds: Int, resumable: Bool) {
        self.session = session
        self.activity = activity
        self.forSeconds = forSeconds
        self.quietSeconds = quietSeconds
        self.resumable = resumable
    }
}

/// Something an agent was started with and came back without.
public enum ServerRestartLoss: String, CaseIterable, Sendable {
    case permissionMode, pluginMissing, launchOptions
}

/// One conversation the current owner tried to resume.
public struct ServerRestartResume: Codable, Equatable, Sendable {
    public let session: UUID
    public let state: ServerRestartResumeState
    public let reason: ServerRestartFailureReason?
    /// Codes for what it came back without. Nil when nothing was lost, or from an older server.
    public let notKept: [String]?

    public init(session: UUID, state: ServerRestartResumeState, reason: ServerRestartFailureReason? = nil,
                notKept: [String]? = nil) {
        self.session = session
        self.state = state
        self.reason = reason
        self.notKept = notKept
    }

    /// Codes a newer server adds are left out.
    public var losses: [ServerRestartLoss] { (notKept ?? []).compactMap(ServerRestartLoss.init(rawValue:)) }
}

/// A terminal that an earlier version's session owner still has.
public struct ServerHeldSession: Codable, Equatable, Sendable {
    public let session: UUID
    /// The version that has it, where the server knows.
    public let heldBy: String?
    /// The server's code for why. Nil while it is on its way to this version.
    public let staying: String?

    public init(session: UUID, heldBy: String? = nil, staying: String? = nil) {
        self.session = session
        self.heldBy = heldBy
        self.staying = staying
    }
}

/// A conversation that an earlier version's host still has.
public struct ServerHeldConversation: Codable, Equatable, Sendable {
    public let id: String
    public let heldBy: String?
    public let staying: String?

    public init(id: String, heldBy: String? = nil, staying: String? = nil) {
        self.id = id
        self.heldBy = heldBy
        self.staying = staying
    }
}

/// Why something is still on an earlier version. Codes a newer server adds read as `other`.
public enum ServerStayingReason: Hashable, Sendable {
    case moving, working, awaitingInput, programRunning, backgroundJobs, recentInput, inputUnknown
    case notResumable, screenIncomplete, folderMissing, noRoom, lowSpace, clientConnected, stopping
    case supervised, unchecked, launchOptions, permissionMode, pluginMissing, backgroundUnknown, other

    public init(code: String?) {
        switch code {
        case nil: self = .moving
        case "working": self = .working
        case "awaitingInput": self = .awaitingInput
        case "programRunning": self = .programRunning
        case "backgroundJobs": self = .backgroundJobs
        case "recentInput": self = .recentInput
        case "inputUnknown": self = .inputUnknown
        case "notResumable": self = .notResumable
        case "screenIncomplete": self = .screenIncomplete
        case "folderMissing": self = .folderMissing
        case "noRoom": self = .noRoom
        case "lowSpace": self = .lowSpace
        case "clientConnected": self = .clientConnected
        case "stopping": self = .stopping
        case "supervised": self = .supervised
        case "unknown": self = .unchecked
        case "launchOptions": self = .launchOptions
        case "permissionMode": self = .permissionMode
        case "pluginMissing": self = .pluginMissing
        case "backgroundUnknown": self = .backgroundUnknown
        default: self = .other
        }
    }

    public var sentence: String {
        switch self {
        case .moving: "Moving to the new version."
        case .working: "Still working."
        case .awaitingInput: "Waiting for your answer."
        case .programRunning: "A program is running."
        case .backgroundJobs: "Work is running in the background."
        case .recentInput: "Used a moment ago."
        case .inputUnknown: "There may be something typed that wasn’t sent."
        case .notResumable: "The agent can’t be resumed yet."
        case .screenIncomplete: "Some of its screen history would be lost."
        case .folderMissing: "Its folder no longer exists."
        case .noRoom: "The new version has no room for another terminal."
        case .lowSpace: "There isn’t enough disk space to move it."
        case .clientConnected: "An older MyTerm window has to close first."
        case .stopping: "Being moved now."
        case .supervised: "Its server is managed separately."
        case .unchecked: "Can’t check right now."
        case .launchOptions: "The agent was started with options MyTerm can’t repeat."
        case .permissionMode: "The agent was started with approvals skipped or loosened."
        case .pluginMissing: "A plugin folder the agent was started with no longer exists."
        case .backgroundUnknown: "MyTerm can’t tell whether this agent still has work in the background."
        case .other: "Still in use."
        }
    }

    /// Whether a person can have it moved now. The server passes over only these.
    public var canMoveNow: Bool {
        switch self {
        case .recentInput, .inputUnknown, .screenIncomplete: true
        default: false
        }
    }
}

/// What to move to the current version now.
public struct ServerMoveRequest: Encodable, Equatable, Sendable {
    public let sessions: [UUID]?
    public let conversations: [String]?
    public let all: Bool?

    public static let all = Self(sessions: nil, conversations: nil, all: true)
    public static func session(_ id: UUID) -> Self { Self(sessions: [id], conversations: nil, all: nil) }
    public static func conversation(_ id: String) -> Self { Self(sessions: nil, conversations: [id], all: nil) }
    /// Exactly these, and nothing else the server happens to hold.
    public static func listed(sessions: [UUID], conversations: [String]) -> Self {
        Self(sessions: sessions.isEmpty ? nil : sessions,
             conversations: conversations.isEmpty ? nil : conversations, all: nil)
    }
}

/// The server's answer. The moves happen after it, and the restart status follows them.
public struct ServerMoveAnswer: Decodable, Equatable, Sendable {
    public struct Entry: Decodable, Equatable, Sendable {
        public let id: String
        /// Nil when it will be moved.
        public let staying: String?

        public init(id: String, staying: String? = nil) {
            self.id = id
            self.staying = staying
        }
    }

    public let sessions: [Entry]?
    public let conversations: [Entry]?
    public let error: String?

    public init(sessions: [Entry]? = nil, conversations: [Entry]? = nil, error: String? = nil) {
        self.sessions = sessions
        self.conversations = conversations
        self.error = error
    }
}

/// This server has no way to move sessions between versions.
public struct ServerMoveUnsupported: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? { "This server can’t move sessions. Restart it to finish the update." }
}

/// Reads a list one entry at a time, so an entry this build cannot read costs only itself.
private struct LossyList<Element: Decodable>: Decodable {
    let elements: [Element]

    private struct Entry: Decodable {
        let value: Element?
        init(from decoder: any Decoder) {
            do { value = try Element(from: decoder) }
            catch { value = nil }
        }
    }

    init(from decoder: any Decoder) throws {
        elements = try decoder.singleValueContainer().decode([Entry].self).compactMap(\.value)
    }
}

/// The server's restart state and how many agents it is still waiting on.
public struct ServerRestartStatus: Codable, Equatable, Sendable {
    public let state: ServerRestartState
    public let busy: Int
    /// The session owner that answered. A restart has worked when a later answer comes from a
    /// different owner. Older servers send none, and zero is not a process.
    public let ownerPid: UInt32?
    /// Why the owner withdrew a restart it had accepted, as one plain sentence.
    public let error: String?

    /// The busy agents. Nil from a server that predates the list, which is not the same as none.
    public let agents: [ServerRestartAgent]?
    /// The conversations this owner tried to resume. Nil from a server that predates the list.
    public let resumes: [ServerRestartResume]?
    /// The full counts, which exceed the lists when the server capped them.
    public let agentsTotal: Int?
    public let resumesTotal: Int?
    /// What is still on an earlier version. Nil from a server that has no such list, which is not
    /// the same as none.
    public let held: [ServerHeldSession]?
    public let heldConversations: [ServerHeldConversation]?
    /// How many terminals are held, which can exceed the list when the server cut it.
    public let heldTotal: Int?
    /// A code for why nothing is moving at all.
    public let trouble: String?
    /// Earlier versions that have nothing left and were asked to leave, and have not.
    public let didNotLeave: [String]?

    public init(state: ServerRestartState, busy: Int, ownerPid: UInt32? = nil, error: String? = nil,
                agents: [ServerRestartAgent]? = nil, resumes: [ServerRestartResume]? = nil,
                agentsTotal: Int? = nil, resumesTotal: Int? = nil, held: [ServerHeldSession]? = nil,
                heldConversations: [ServerHeldConversation]? = nil, heldTotal: Int? = nil, trouble: String? = nil,
                didNotLeave: [String]? = nil) {
        self.state = state
        self.busy = busy
        self.ownerPid = ownerPid
        self.error = error
        self.agents = agents
        self.resumes = resumes
        self.agentsTotal = agentsTotal
        self.resumesTotal = resumesTotal
        self.held = held
        self.heldConversations = heldConversations
        self.heldTotal = heldTotal
        self.trouble = trouble
        self.didNotLeave = didNotLeave
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = try values.decode(ServerRestartState.self, forKey: .state)
        busy = try values.decode(Int.self, forKey: .busy)
        ownerPid = try values.decodeIfPresent(UInt32.self, forKey: .ownerPid)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        agents = try values.decodeIfPresent(LossyList<ServerRestartAgent>.self, forKey: .agents)?.elements
        resumes = try values.decodeIfPresent(LossyList<ServerRestartResume>.self, forKey: .resumes)?.elements
        agentsTotal = try values.decodeIfPresent(Int.self, forKey: .agentsTotal)
        resumesTotal = try values.decodeIfPresent(Int.self, forKey: .resumesTotal)
        held = try values.decodeIfPresent(LossyList<ServerHeldSession>.self, forKey: .held)?.elements
        heldConversations = try values.decodeIfPresent(LossyList<ServerHeldConversation>.self,
                                                       forKey: .heldConversations)?.elements
        heldTotal = try values.decodeIfPresent(Int.self, forKey: .heldTotal)
        trouble = try values.decodeIfPresent(String.self, forKey: .trouble)
        didNotLeave = try values.decodeIfPresent([String].self, forKey: .didNotLeave)
    }

    /// The owner's pid when the server reported a real one.
    public var ownerIdentity: UInt32? { ownerPid.flatMap { $0 > 0 ? $0 : nil } }
}

/// The connection ended after a restart request may have reached the server, so the request may
/// have taken effect even though no answer arrived. A restart that stops the owner closes the very
/// connection its answer travels on.
public struct ServerRestartAcknowledgementLost: LocalizedError, Sendable {
    public let underlying: String
    public init(underlying: String) { self.underlying = underlying }
    public var errorDescription: String? { underlying }
}

public enum ServerRestartAnswer: Equatable, Sendable {
    case status(ServerRestartStatus)
    /// The server rejected the request as unknown: it predates server-driven restarts.
    case unsupported

    private static let unrecognisedRequestMessage = Data("Start or attach to a terminal session first".utf8)
    private struct Request: Encodable {
        let action: ServerRestartAction
        let ownerPid: UInt32?
    }

    /// The request payload: a 16-byte client id, then the action as JSON. The Mac app is a local
    /// client with no relay identity, so its id is all zeros.
    /// `ownerPid` names the session owner the request is meant for. A server whose owner differs
    /// has restarted since, and answers with its state instead of acting.
    public static func requestPayload(for action: ServerRestartAction, ownerPid: UInt32? = nil) throws -> Data {
        Data(count: 16) + (try JSONEncoder().encode(Request(action: action, ownerPid: ownerPid)))
    }

    /// Interprets the reply to a restart request.
    /// - Parameter payload: The `restartStatus` frame payload.
    public static func decode(replyPayload payload: Data) throws -> Self {
        .status(try JSONDecoder().decode(ServerRestartStatus.self, from: payload))
    }

    /// Interprets the message an older server ends the connection with instead of replying.
    /// Returns nil for any other message, which is a real failure to report as written.
    public static func decode(endedWith message: Data) -> Self? {
        message == unrecognisedRequestMessage ? .unsupported : nil
    }
}

/// Asks the running local server to restart itself.
public protocol ServerRestarting: Sendable {
    /// Applies `action` and returns the server's restart state afterwards. It never starts a
    /// server: a restart request that launched one would restart something nobody chose to run.
    /// - Parameter ownerPid: The session owner the caller has been waiting on, if it knows one.
    func send(_ action: ServerRestartAction, ownerPid: UInt32?) async throws -> ServerRestartAnswer

    /// Brings whatever the server restarts from up to date, before any request is sent. A server
    /// restarts itself from the definition its job manager holds, which can predate this app.
    func prepare() async throws

    /// Moves what a person asked for to the current version, without restarting anything.
    func move(_ request: ServerMoveRequest) async throws -> ServerMoveAnswer
}

extension ServerRestarting {
    public func prepare() async throws {}

    public func move(_ request: ServerMoveRequest) async throws -> ServerMoveAnswer { throw ServerMoveUnsupported() }

    public func send(_ action: ServerRestartAction) async throws -> ServerRestartAnswer {
        try await send(action, ownerPid: nil)
    }
}
