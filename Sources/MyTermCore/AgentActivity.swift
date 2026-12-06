import Foundation

/// What a coding agent running in a terminal is doing.
public enum AgentActivity: String, Codable, Equatable, Hashable, Sendable {
    /// The agent is running and has nothing in progress.
    ///
    /// This is what starting an agent, and resuming one, report. A pane that comes back to a
    /// conversation is sitting where the user left it, so it must not read as working, and it has
    /// nothing for the user to act on either.
    case ready
    /// The agent is working. Anything the pane was waiting for is resolved.
    case working
    /// The agent finished its turn.
    case finished
    /// The agent asked a question, or asked for permission, and cannot continue alone.
    case awaitingInput
    /// The agent stopped. The pane is back to its shell and has nothing left to resume.
    case exited
}

public struct AgentActivityReport: Codable, Equatable, Hashable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case agent, activity, sessionID, workingDirectory, codexLauncher, toolRequestID, sessionTitle, turnID, beginsTurn, isStatusSnapshot, isWorkStart, toolCallID, capturedAt, claudeConfiguration, isNativeClaudeEvent, observerSequence, antigravityRoute
    }

    // Socket reports must obey the same resume-identifier limits as terminal hook reports.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try values.decode(String.self, forKey: .agent),
            activity: try values.decode(AgentActivity.self, forKey: .activity),
            sessionID: try values.decodeIfPresent(String.self, forKey: .sessionID),
            workingDirectory: try values.decodeIfPresent(URL.self, forKey: .workingDirectory),
            codexLauncher: try values.decodeIfPresent(CodexLauncher.self, forKey: .codexLauncher),
            toolRequestID: try values.decodeIfPresent(String.self, forKey: .toolRequestID),
            sessionTitle: try values.decodeIfPresent(String.self, forKey: .sessionTitle),
            turnID: try values.decodeIfPresent(String.self, forKey: .turnID),
            beginsTurn: try values.decodeIfPresent(Bool.self, forKey: .beginsTurn) ?? false,
            isStatusSnapshot: try values.decodeIfPresent(Bool.self, forKey: .isStatusSnapshot) ?? false,
            isWorkStart: try values.decodeIfPresent(Bool.self, forKey: .isWorkStart) ?? false,
            toolCallID: try values.decodeIfPresent(String.self, forKey: .toolCallID),
            capturedAt: try values.decodeIfPresent(Double.self, forKey: .capturedAt),
            claudeConfiguration: try values.decodeIfPresent(ClaudeConfiguration.self, forKey: .claudeConfiguration),
            isNativeClaudeEvent: try values.decodeIfPresent(Bool.self, forKey: .isNativeClaudeEvent) ?? false,
            observerSequence: try values.decodeIfPresent(Int.self, forKey: .observerSequence),
            antigravityRoute: AntigravityRoute.decode(from: values, forKey: .antigravityRoute)
        )
    }

    /// The agent that reported, lowercased.
    public let agent: String
    public let activity: AgentActivity
    /// The agent's own identifier for the conversation, when the hook reported one.
    ///
    /// This is what an agent takes back on its resume command, so it is the whole basis of
    /// bringing a session back after a restart.
    public let sessionID: String?
    public let workingDirectory: URL?
    public let codexLauncher: CodexLauncher?
    public let antigravityRoute: AntigravityRoute?
    /// Correlation key shared by a waiting report and the activity that resolves it.
    public let toolRequestID: String?
    public let sessionTitle: String?
    public let turnID: String?
    public let beginsTurn: Bool
    public let isStatusSnapshot: Bool
    public let isWorkStart: Bool
    /// Fingerprint of the native ID shared by one tool's start and completion.
    public let toolCallID: String?
    /// Monotonic time captured before hook parsing or status-script execution can reorder reports.
    public let capturedAt: Double?
    /// Where Claude Code keeps its sign-in, which decides the account it runs as.
    /// Nil for other agents, and for hooks too old to say.
    public let claudeConfiguration: ClaudeConfiguration?
    public let isNativeClaudeEvent: Bool
    /// Where a Claude activity mod snapshot falls in its turn. A higher number describes the turn
    /// later, whatever order the reports arrive in. Nil for every other report.
    public let observerSequence: Int?

    public init(agent: String, activity: AgentActivity, sessionID: String? = nil, workingDirectory: URL? = nil, codexLauncher: CodexLauncher? = nil, toolRequestID: String? = nil, sessionTitle: String? = nil, turnID: String? = nil, beginsTurn: Bool = false, isStatusSnapshot: Bool = false, isWorkStart: Bool = false, toolCallID: String? = nil, capturedAt: Double? = nil, claudeConfiguration: ClaudeConfiguration? = nil, isNativeClaudeEvent: Bool = false, observerSequence: Int? = nil, antigravityRoute: AntigravityRoute? = nil) {
        let name = agent == "agy" ? "antigravity" : agent
        self.agent = name
        self.activity = activity
        self.sessionID = AgentSessionHandle.validatedSessionID(sessionID)
        self.workingDirectory = workingDirectory
        self.codexLauncher = codexLauncher
        self.antigravityRoute = name == "antigravity" ? antigravityRoute : nil
        self.sessionTitle = AgentSessionTitle.sanitized(sessionTitle)
        // Turn IDs are opaque comparison values, not command arguments. Native hooks
        // fingerprint them before transport; recovery's identifier rules do not apply.
        self.turnID = turnID
        self.beginsTurn = beginsTurn
        self.isStatusSnapshot = isStatusSnapshot
        self.isWorkStart = isWorkStart
        self.toolCallID = Self.validFingerprint(toolCallID)
        self.capturedAt = capturedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.toolRequestID = Self.validFingerprint(toolRequestID)
        self.claudeConfiguration = claudeConfiguration
        self.isNativeClaudeEvent = agent == "claude" && isNativeClaudeEvent
        self.observerSequence = self.isNativeClaudeEvent ? observerSequence.flatMap { $0 > 0 ? $0 : nil } : nil
    }

    private static func validFingerprint(_ value: String?) -> String? {
        value.flatMap {
            $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? $0 : nil
        }
    }

    public func replacingActivity(_ activity: AgentActivity, isStatusSnapshot: Bool? = nil) -> Self {
        Self(agent: agent, activity: activity, sessionID: sessionID, workingDirectory: workingDirectory,
             codexLauncher: codexLauncher, toolRequestID: toolRequestID, sessionTitle: sessionTitle,
             turnID: turnID, beginsTurn: beginsTurn, isStatusSnapshot: isStatusSnapshot ?? self.isStatusSnapshot,
             isWorkStart: isWorkStart, toolCallID: toolCallID, capturedAt: capturedAt,
             claudeConfiguration: claudeConfiguration, isNativeClaudeEvent: isNativeClaudeEvent,
             observerSequence: observerSequence, antigravityRoute: antigravityRoute)
    }

    public func replacingClaudeConfiguration(_ claudeConfiguration: ClaudeConfiguration?) -> Self {
        Self(agent: agent, activity: activity, sessionID: sessionID, workingDirectory: workingDirectory,
             codexLauncher: codexLauncher, toolRequestID: toolRequestID, sessionTitle: sessionTitle,
             turnID: turnID, beginsTurn: beginsTurn, isStatusSnapshot: isStatusSnapshot, isWorkStart: isWorkStart,
             toolCallID: toolCallID, capturedAt: capturedAt, claudeConfiguration: claudeConfiguration,
             isNativeClaudeEvent: isNativeClaudeEvent, observerSequence: observerSequence,
             antigravityRoute: antigravityRoute)
    }

    public func replacingTurnID(_ turnID: String?) -> Self {
        Self(agent: agent, activity: activity, sessionID: sessionID, workingDirectory: workingDirectory,
             codexLauncher: codexLauncher, toolRequestID: toolRequestID, sessionTitle: sessionTitle,
             turnID: turnID, beginsTurn: beginsTurn, isStatusSnapshot: isStatusSnapshot, isWorkStart: isWorkStart,
             toolCallID: toolCallID, capturedAt: capturedAt, claudeConfiguration: claudeConfiguration,
             isNativeClaudeEvent: isNativeClaudeEvent, observerSequence: observerSequence,
             antigravityRoute: antigravityRoute)
    }
}

/// The escape sequence an agent hook writes to its terminal to report what the agent is doing.
///
/// A hook writes `ESC ]7337;agent=claude;event=finished;session=<id> ESC \` to the pane's TTY.
/// Terminals that do not know the code ignore it, so the same hook is safe outside MyTerm.
public enum AgentActivityMarker {
    public static let oscCode = 7337

    /// Longer payloads are ignored rather than parsed, so a stream of text cannot become a report.
    /// The payload arrives as terminal bytes, so the cap counts bytes rather than characters.
    public static let maximumPayloadBytes = 8192

    public static func report(fromPayload payload: String) -> AgentActivityReport? {
        guard payload.utf8.count <= maximumPayloadBytes else { return nil }
        var agent: String?
        var activity: AgentActivity?
        var sessionID: String?
        var directory: URL?
        var launcher: CodexLauncher?
        var antigravityRoute: AntigravityRoute?
        var toolRequestID: String?
        var sessionTitle: String?
        var turnID: String?
        var beginsTurn = false
        var isStatusSnapshot = false
        var isWorkStart = false
        var toolCallID: String?
        var capturedAt: Double?
        var claudeConfiguration: ClaudeConfiguration?
        var validRecoveryMetadata = true
        var isNativeClaudeEvent = false
        var observerSequence: Int?

        for field in payload.split(separator: ";", omittingEmptySubsequences: true) {
            let pair = field.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty || key == "agy_route" else { continue }
            switch key {
            case "agent":
                agent = value.lowercased()
            case "event":
                activity = self.activity(named: value.lowercased())
            case "session", "session_id", "sessionid":
                sessionID = value
            case "cwd64":
                if let data = Data(base64Encoded: value), let path = String(data: data, encoding: .utf8),
                   path.hasPrefix("/"), path.utf8.count <= 4096,
                   path.rangeOfCharacter(from: .controlCharacters) == nil {
                    directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                } else { validRecoveryMetadata = false }
            case "launcher":
                launcher = CodexLauncher(rawValue: value)
                if launcher == nil { validRecoveryMetadata = false }
            case "agy_route":
                antigravityRoute = AntigravityRoute(rawValue: String(value)) ?? .unknown
            case "tool":
                toolRequestID = String(value)
            case "title64":
                if let data = Data(base64Encoded: value), let title = String(data: data, encoding: .utf8) {
                    sessionTitle = title
                }
            case "turn":
                turnID = String(value)
            case "turn_start":
                beginsTurn = value == "1"
            case "snapshot":
                isStatusSnapshot = value == "1"
            case "claude_observer":
                isNativeClaudeEvent = value == "1"
            case "work_start":
                isWorkStart = value == "1"
            case "call":
                toolCallID = String(value)
            case "captured":
                capturedAt = Double(value)
            case "seq":
                observerSequence = sequence(value)
            case "config":
                if value == "default" { claudeConfiguration = .standard }
            case "config64":
                claudeConfiguration = absoluteDirectory(base64: value).map(ClaudeConfiguration.directory)
            default:
                continue
            }
        }

        guard let agent, let activity else { return nil }
        return AgentActivityReport(agent: agent, activity: activity, sessionID: validRecoveryMetadata ? sessionID : nil, workingDirectory: directory, codexLauncher: launcher, toolRequestID: toolRequestID, sessionTitle: sessionTitle, turnID: turnID, beginsTurn: beginsTurn, isStatusSnapshot: isStatusSnapshot, isWorkStart: isWorkStart, toolCallID: toolCallID, capturedAt: capturedAt, claudeConfiguration: claudeConfiguration, isNativeClaudeEvent: isNativeClaudeEvent, observerSequence: observerSequence, antigravityRoute: antigravityRoute)
    }

    /// Plain decimal digits only: a sign, a leading zero or an exponent is not something the mod sends.
    private static func sequence(_ value: String) -> Int? {
        guard (1...15).contains(value.utf8.count), value.utf8.first != 48,
              value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private static func absoluteDirectory(base64 value: String) -> URL? {
        guard let data = Data(base64Encoded: value), let path = String(data: data, encoding: .utf8),
              path.hasPrefix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// Accepts the names other terminals already use for these states, so one hook can serve several apps.
    ///
    /// "idle" means a finished turn here, because that is what the terminals this vocabulary comes
    /// from mean by it. A session that is merely open reports "ready".
    private static func activity(named name: String) -> AgentActivity? {
        switch name {
        case "ready", "started", "session_start", "sessionstart":
            .ready
        case "working", "busy":
            .working
        case "finished", "idle", "stop":
            .finished
        case "awaiting_input", "awaitinginput", "waiting", "notification":
            .awaitingInput
        case "exited", "session_end", "sessionend":
            .exited
        default:
            nil
        }
    }
}

/// How an activity report drives the cook that sits beside a tab.
///
/// There is no separate idle cook. A session that has only started, or has ended, has nothing to
/// say: the tab goes back to its own icon and the sidebar row goes quiet.
extension AgentActivity {
    /// Whether this state puts a cook beside the tab at all.
    public var showsCook: Bool {
        switch self {
        case .working, .finished, .awaitingInput:
            true
        case .ready, .exited:
            false
        }
    }

    /// What a tab is left showing once the user has looked at it.
    ///
    /// A question outlives being read, because reading a question does not answer it: the agent
    /// clears it by reporting `working` when the user finally replies. A finished turn has been
    /// seen, so the cook goes away.
    public var afterReading: AgentActivity? {
        switch self {
        case .working, .awaitingInput:
            self
        case .finished, .ready, .exited:
            nil
        }
    }

    /// Whether the state is asking the user for something, which is what a notification announces.
    public var needsAttention: Bool {
        switch self {
        case .finished, .awaitingInput:
            true
        case .working, .ready, .exited:
            false
        }
    }

    /// A workspace row shows one cook for every tab inside it. The most urgent one wins.
    public static func mostUrgent(of activities: some Sequence<AgentActivity>) -> AgentActivity? {
        activities.filter(\.showsCook).max { $0.urgency < $1.urgency }
    }

    private var urgency: Int {
        switch self {
        case .awaitingInput: 2
        case .finished: 1
        case .working: 0
        case .ready, .exited: -1
        }
    }

    /// What the state means, for tooltips and VoiceOver.
    public var attentionDescription: String {
        switch self {
        case .working:
            "Agent is working"
        case .finished:
            "Agent finished"
        case .awaitingInput:
            "Agent is waiting for you"
        case .ready:
            "Agent is ready"
        case .exited:
            "Agent stopped"
        }
    }
}
