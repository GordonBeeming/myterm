import Foundation
import MyTermCore

/// A tab a restart report talks about.
struct RestartTabRef: Equatable, Sendable {
    let workspaceID: WorkspaceID
    let tabID: TabID
    let workspaceName: String
    let tabName: String
    /// The server's session for the tab, which is how its lists name it.
    let serverSession: UUID?
}

/// Why the app already knows an agent will not come back by itself.
enum RestartResumeProblem: Equatable, Sendable {
    case noSavedSession, folderMissing, restorationOff
}

/// An agent the app expects to see again after the restart.
struct RestartExpectedAgent: Equatable, Sendable {
    let tab: RestartTabRef
    let agent: AgentIdentity
    var problem: RestartResumeProblem?
    /// What the app's own hooks say it is doing, for a server that sends no list.
    var activity: ServerRestartActivity?
    var activitySince: Date?
}

/// What the app can see at one moment.
struct RestartInventory: Equatable, Sendable {
    var agents: [RestartExpectedAgent] = []
    var connecting: [RestartTabRef] = []
}

enum RestartProblem: Equatable, Sendable {
    case noSavedSession, folderMissing, restorationOff, timedOut
    case resumeFailed(ServerRestartFailureReason?)
}

enum RestartRowState: Equatable, Sendable {
    case working, awaitingInput, stuck, connecting
    case waiting, resuming, waitingForNetwork, back
    case problem(RestartProblem)

    var isProblem: Bool {
        if case .problem = self { return true }
        return false
    }
}

struct RestartRow: Identifiable, Equatable, Sendable {
    let tab: RestartTabRef
    /// Nil for a tab that is only still connecting.
    let agent: AgentIdentity?
    let state: RestartRowState
    /// How long the state has held, where that is worth saying.
    var duration: TimeInterval?
    var isRetrying = false
    /// What an agent that is back came back without.
    var losses: [ServerRestartLoss] = []

    /// Whether a finished report should show it without being asked.
    var needsSaying: Bool { state.isProblem || !losses.isEmpty }

    var id: TabID { tab.tabID }
}

/// One restart from the wait to the last agent coming back. It only merges what it is told, so
/// every state the window can show is testable without a server or a window.
struct RestartReport: Equatable, Sendable {
    enum Stage: Equatable, Sendable {
        case waiting, restarting, resuming
        case serverFailed(String)
    }

    /// A working agent whose tab has printed nothing for this long is probably wedged.
    static let stuckAfterSeconds = 30 * 60
    static let resumeTimeout: TimeInterval = 5 * 60
    /// An agent can report and still fail early, which the server then retries. Longer than the
    /// server's early failure window, so that is seen before the report is final.
    static let settleWindow: TimeInterval = 60
    /// The server can still be reporting the failure a retry is replacing for this long.
    private static let retryGrace: TimeInterval = 10

    private(set) var stage: Stage = .waiting
    private(set) var agents: [RestartExpectedAgent] = []
    private(set) var connecting: [RestartTabRef] = []
    private(set) var now: Date
    private(set) var resumingSince: Date?
    /// When the old shells may first have stopped. An agent can report from its new shell before
    /// the app has heard from the new server, and that report counts.
    private(set) var evidenceSince: Date?
    private let timeout: TimeInterval
    private var blockers: [ServerRestartAgent]?
    private var blockingCount = 0
    private var resumes: [UUID: ServerRestartResume] = [:]
    /// Tabs whose agent reported to the app. The server's own answer for a tab outranks this.
    private var reportedTabs: Set<TabID> = []
    private var backSince: [TabID: Date] = [:]
    private var retries: [TabID: (at: Date, replaced: ServerRestartResume?)] = [:]

    init(inventory: RestartInventory, now: Date, timeout: TimeInterval = RestartReport.resumeTimeout) {
        self.now = now
        self.timeout = timeout
        refresh(inventory)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.stage == rhs.stage && lhs.agents == rhs.agents && lhs.connecting == rhs.connecting && lhs.now == rhs.now
            && lhs.blockers == rhs.blockers && lhs.blockingCount == rhs.blockingCount && lhs.resumes == rhs.resumes
            && lhs.reportedTabs == rhs.reportedTabs && lhs.backSince == rhs.backSince && lhs.retries.mapValues(\.at) == rhs.retries.mapValues(\.at)
    }

    // MARK: Updates

    /// Takes in what the app sees now. The expected list is only followed while waiting: once the
    /// shells stop, the app no longer sees the agents it has to account for.
    mutating func refresh(_ inventory: RestartInventory) {
        guard stage == .waiting else { return }
        var seen = Set<TabID>()
        agents = inventory.agents.filter { seen.insert($0.tab.tabID).inserted }
        connecting = inventory.connecting.filter { seen.insert($0.tabID).inserted }
    }

    mutating func recordWaiting(blockingCount: Int, blockers: [ServerRestartAgent]?, now: Date) {
        guard stage == .waiting else { return }
        self.blockingCount = blockingCount
        self.blockers = blockers
        self.now = now
        // The old server still answers, so whatever looked like the restart was not it.
        evidenceSince = nil
    }

    mutating func shellsMayStop(at date: Date) {
        if evidenceSince == nil { evidenceSince = date }
    }

    mutating func beginRestarting(at date: Date) {
        shellsMayStop(at: date)
        if stage == .waiting { stage = .restarting }
    }

    mutating func beginResuming(at date: Date) {
        stage = .resuming
        resumingSince = date
        shellsMayStop(at: date)
        now = date
    }

    mutating func serverFailed(_ reason: String) {
        stage = .serverFailed(reason)
    }

    /// - Parameters:
    ///   - resumes: The new owner's list, when it sends one.
    ///   - live: Tabs whose agent has reported through its hook since `evidenceSince`.
    mutating func recordResumes(_ resumes: [ServerRestartResume]?, live: Set<TabID>, now: Date) {
        self.now = now
        for resume in resumes ?? [] {
            if let tab = agents.first(where: { $0.tab.serverSession == resume.session })?.tab.tabID,
               let retry = retries[tab], resume == retry.replaced,
               now.timeIntervalSince(retry.at) < Self.retryGrace {
                continue
            }
            self.resumes[resume.session] = resume
        }
        reportedTabs.formUnion(live)
        for agent in agents {
            let tab = agent.tab.tabID
            if state(of: agent) != .back { backSince[tab] = nil }
            else if backSince[tab] == nil { backSince[tab] = now }
        }
    }

    /// A person asked for one failed agent to be resumed again.
    mutating func retry(_ tab: TabID, at date: Date) {
        let session = agents.first { $0.tab.tabID == tab }?.tab.serverSession
        retries[tab] = (date, session.flatMap { resumes[$0] })
        if let session { resumes[session] = nil }
        reportedTabs.remove(tab)
        backSince[tab] = nil
        now = date
    }

    // MARK: Outputs

    var total: Int { agents.count }
    var backCount: Int { agents.count { state(of: $0) == .back } }
    var problemCount: Int { agents.count { state(of: $0).isProblem } }

    var isFinished: Bool {
        guard stage == .resuming else { return false }
        return agents.allSatisfy { let state = state(of: $0); return state == .back || state.isProblem }
    }

    /// Whether anything could still change: a late success, a retry, or an early failure.
    var needsFollowing: Bool {
        guard stage == .resuming else { return false }
        return backCount < total || backSince.values.contains { now.timeIntervalSince($0) < Self.settleWindow }
    }

    /// Agents that will not come back by themselves, to say before anything is stopped.
    var unresumable: [RestartExpectedAgent] { agents.filter { $0.problem != nil } }

    /// Busy agents the server counts that the app cannot put a name to.
    var unidentifiedBlockers: Int { max(0, blockingCount - blockerRows.count) }

    var blockerRows: [RestartRow] {
        guard let blockers else {
            return agents.compactMap { agent in
                guard let activity = agent.activity else { return nil }
                return RestartRow(tab: agent.tab, agent: agent.agent,
                                  state: activity == .awaitingInput ? .awaitingInput : .working,
                                  duration: agent.activitySince.map { max(0, now.timeIntervalSince($0)) })
            }
        }
        var seen = Set<TabID>()
        return blockers.compactMap { blocker in
            guard let agent = agents.first(where: { $0.tab.serverSession == blocker.session }),
                  seen.insert(agent.tab.tabID).inserted else { return nil }
            if blocker.activity == .working, blocker.quietSeconds >= Self.stuckAfterSeconds {
                return RestartRow(tab: agent.tab, agent: agent.agent, state: .stuck,
                                  duration: TimeInterval(blocker.quietSeconds))
            }
            return RestartRow(tab: agent.tab, agent: agent.agent,
                              state: blocker.activity == .awaitingInput ? .awaitingInput : .working,
                              duration: TimeInterval(blocker.forSeconds))
        }
    }

    var connectingRows: [RestartRow] {
        connecting.map { RestartRow(tab: $0, agent: nil, state: .connecting) }
    }

    /// Every expected agent, problems first, then those still coming, then those back, where the
    /// ones that lost something come first.
    var resumeRows: [RestartRow] {
        let rows = agents.map { agent in
            let state = state(of: agent)
            let resume = agent.tab.serverSession.flatMap { resumes[$0] }
            return RestartRow(tab: agent.tab, agent: agent.agent, state: state,
                              isRetrying: retries[agent.tab.tabID] != nil,
                              losses: state == .back ? resume?.losses ?? [] : [])
        }
        func rank(_ row: RestartRow) -> Int {
            if row.state.isProblem { return 0 }
            guard row.state == .back else { return 1 }
            return row.losses.isEmpty ? 3 : 2
        }
        return rows.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    private func state(of agent: RestartExpectedAgent) -> RestartRowState {
        let tab = agent.tab.tabID
        let resume = agent.tab.serverSession.flatMap { resumes[$0] }
        if resume?.state == .back { return .back }
        if resume == nil || resume?.state == .unknown, reportedTabs.contains(tab) { return .back }
        if resume?.state == .failed { return .problem(.resumeFailed(resume?.reason)) }
        let retry = retries[tab]
        if resume == nil, retry == nil, let problem = agent.problem {
            switch problem {
            case .noSavedSession: return .problem(.noSavedSession)
            case .folderMissing: return .problem(.folderMissing)
            case .restorationOff: return .problem(.restorationOff)
            }
        }
        if let since = retry?.at ?? resumingSince, now.timeIntervalSince(since) >= timeout {
            return .problem(.timedOut)
        }
        switch resume?.state {
        case .resuming: return .resuming
        case .waitingForNetwork: return .waitingForNetwork
        case .back: return .back
        case .waiting, .failed, .unknown: return .waiting
        case nil: return retry == nil ? .waiting : .resuming
        }
    }

    var headline: String {
        switch stage {
        case .waiting:
            let count = max(blockingCount, blockerRows.count)
            return count > 0 ? "Waiting for \(Self.agentCount(count)) to finish" : "Waiting for agents to finish"
        case .restarting:
            return "Restarting the local server…"
        case .resuming:
            guard total > 0 else { return "The local server restarted" }
            if backCount == total { return total == 1 ? "1 agent is back" : "All \(total) agents are back" }
            if isFinished { return total == 1 ? "The agent didn’t come back" : "\(backCount) of \(total) agents are back" }
            return "\(backCount) of \(total) agents back"
        case .serverFailed:
            return "The local server didn’t restart"
        }
    }

    static func agentCount(_ count: Int) -> String { "\(count) \(count == 1 ? "agent" : "agents")" }
}

// MARK: Words

extension RestartProblem {
    func sentence(agent: AgentIdentity?) -> String {
        let name = agent?.displayName ?? "The agent"
        switch self {
        case .noSavedSession: return "No saved session, so it opened as a plain shell."
        case .folderMissing, .resumeFailed(.folderMissing): return "The folder no longer exists."
        case .restorationOff: return "Restoring agent sessions is off in Settings."
        case .timedOut: return "\(name) didn’t come back in time."
        case .resumeFailed(let reason):
            switch reason {
            case .noPrompt: return "Its shell didn’t reach a prompt."
            case .noShellIntegration: return "MyTerm can’t tell when this shell is ready, so it didn’t resume the agent."
            case .paneBusy: return "The tab was busy, so it wasn’t resumed."
            case .wrongFolder: return "The shell opened in a different folder."
            case .networkTimeout: return "The network wasn’t available in time."
            case .launchFailed: return "\(name) couldn’t be started."
            case .agentFailed: return "\(name) stopped with an error."
            case .cancelled: return "Resuming was cancelled."
            case .ended: return "\(name) closed before it finished starting."
            case .stillRunning: return "\(name) may still be running from before, so it wasn’t started again."
            case .folderMissing, .unknown, nil: return "\(name) didn’t come back."
            }
        }
    }
}

extension ServerRestartLoss {
    /// Said after the restart, about an agent that is back.
    var sentence: String {
        switch self {
        case .permissionMode: "Came back asking for approvals again."
        case .pluginMissing: "Came back without a plugin, because the plugin’s folder no longer exists."
        case .launchOptions: "Came back without some of the options it was started with."
        }
    }
}

extension RestartResumeProblem {
    /// Said before the restart, about what will happen.
    var warning: String {
        switch self {
        case .noSavedSession: "No saved session. It will reopen as a plain shell."
        case .folderMissing: "The folder no longer exists. It will reopen as a plain shell."
        case .restorationOff: "Restoring agent sessions is off. It will reopen as a plain shell."
        }
    }
}

// MARK: Older versions

/// A terminal or conversation that is still on an earlier version after an update.
struct OlderVersionRow: Identifiable, Equatable, Sendable {
    enum Target: Hashable, Sendable {
        case terminal(UUID)
        case conversation(String)
    }

    let target: Target
    /// Nil for one that no tab on this Mac shows, such as a terminal a phone started.
    let tab: RestartTabRef?
    let title: String
    let version: String?
    let reason: ServerStayingReason

    var id: Target { target }

    var detail: String {
        let kind = switch target {
        case .terminal: "Terminal"
        case .conversation: "Conversation"
        }
        return [kind, version.map { "version \($0)" } ?? "earlier version"].joined(separator: " · ")
    }

    var moveRequest: ServerMoveRequest {
        switch target {
        case .terminal(let session): .session(session)
        case .conversation(let id): .conversation(id)
        }
    }
}

/// What the window knows about earlier versions.
struct OlderVersionList: Equatable, Sendable {
    var rows: [OlderVersionRow]
    /// Whether the server says what terminals it has on earlier versions. Without that, an empty
    /// list does not mean everything is on the new one.
    var isComplete: Bool
    /// Terminals the server counts but did not list.
    var unlisted = 0
    /// The conversations could not be asked about, so there may be more than the rows show.
    var conversationsUnknown = false
    /// Only some of the conversations were listed.
    var isPartial = false
    /// The server has not answered since this was read.
    var isStale = false
    /// Why nothing is moving at all, as a sentence.
    var trouble: String?
    /// An earlier version that should have gone and has not.
    var lingering: String?

    var canMoveAny: Bool { rows.contains { $0.reason.canMoveNow } }

    /// - Parameters:
    ///   - terminals: Nil from a server that has no such list.
    ///   - conversations: Every listed conversation; only those an earlier host has are kept.
    ///   - tabs: The tab showing a terminal's server session or a conversation, on this Mac.
    init(terminals: [ServerHeldSession]?, heldConversations: [ServerHeldConversation]?,
         conversations: [ConversationSummary], tabs: [OlderVersionRow.Target: RestartTabRef],
         total: Int? = nil, trouble: String? = nil, didNotLeave: [String]? = nil,
         conversationsUnknown: Bool = false, isPartial: Bool = false) {
        func name(_ tab: RestartTabRef) -> String { "\(tab.workspaceName) / \(tab.tabName)" }
        var rows = (terminals ?? []).map { held in
            let tab = tabs[.terminal(held.session)]
            return OlderVersionRow(
                target: .terminal(held.session), tab: tab, title: tab.map(name) ?? "Terminal not open on this Mac",
                version: held.heldBy, reason: ServerStayingReason(code: held.staying)
            )
        }
        let listed = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let held = heldConversations ?? conversations.compactMap { summary in
            summary.staying.map { ServerHeldConversation(id: summary.id, heldBy: summary.heldBy, staying: $0) }
        }
        rows += held.map { held in
            let tab = tabs[.conversation(held.id)]
            let title = tab.map(name) ?? listed[held.id].map(\.title).flatMap { $0.isEmpty ? nil : $0 }
            return OlderVersionRow(
                target: .conversation(held.id), tab: tab, title: title ?? "Conversation",
                version: held.heldBy, reason: ServerStayingReason(code: held.staying)
            )
        }
        self.rows = rows
        self.conversationsUnknown = conversationsUnknown
        self.isPartial = isPartial
        isComplete = terminals != nil
        unlisted = max(0, (total ?? 0) - (terminals?.count ?? 0))
        self.trouble = trouble.map { code in
            code == "updateUnfinished"
                ? "Nothing can be moved until the server update finishes. Check for a server update to finish it."
                : "Nothing can be moved right now."
        }
        lingering = (didNotLeave?.isEmpty ?? true) ? nil : "The earlier version is empty but is still running."
    }

    /// Nothing is shown when there is nothing to say: a server with no list and no held
    /// conversations.
    var isShown: Bool {
        isComplete || !rows.isEmpty || unlisted > 0 || conversationsUnknown || isPartial || trouble != nil
    }
    /// Only a fresh and complete answer with nothing wrong in it may say everything has moved.
    var isCurrent: Bool {
        isComplete && !conversationsUnknown && !isPartial && !isStale && trouble == nil
            && rows.isEmpty && unlisted == 0
    }

    /// What keeps the answer from being trusted, apart from `trouble`.
    var doubt: String? {
        if conversationsUnknown { return "Couldn’t check the conversations. Trying again." }
        if isStale { return "The server isn’t answering. Trying again." }
        if isPartial { return "There are too many conversations to check them all." }
        return nil
    }

    var explanation: String {
        let automatic = "These move by themselves once they’re idle."
        guard rows.contains(where: { $0.reason == .inputUnknown }) else { return automatic }
        return automatic + " A tab you haven’t used since the update needs one more Return, or Move Now."
    }
}
