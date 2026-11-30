/// Native status callbacks repeat while metadata changes. Tool completion and delayed
/// hooks must not clear another question or a newer Grok prompt's attention state.
public struct AgentReportFilter: Sendable {
    private var agent: String?
    private var session: String?
    private var turn: String?
    private var pending: [String: AgentActivityReport] = [:]
    private var activeTools: [String: AgentActivityReport] = [:]
    private var last: AgentActivityReport?
    private var hasWorked = false
    private var settled = false
    private var settledAt: Double?
    private var latestSnapshotAt: Double?
    private var latestWorkStartAt: Double?
    private var turnWaits: [AgentActivityReport] = []
    private var completedCalls: Set<String> = []
    private var canContinueAfterStop = false

    public init() {}

    public var pendingReports: [AgentActivityReport] {
        pending.values.map { $0.replacingTurnID($0.turnID ?? turn) } + turnWaits
    }

    public var restorationReports: [AgentActivityReport] {
        activeTools.values.map { $0.replacingTurnID($0.turnID ?? turn) } + pendingReports
    }

    public mutating func process(_ incoming: AgentActivityReport) -> AgentActivityReport? {
        if incoming.isNativeClaudeEvent {
            guard incoming.sessionID != nil, incoming.turnID != nil else { return nil }
            return processIdentifiedTurn(incoming)
        }
        if incoming.agent == "codex" {
            return processIdentifiedTurn(incoming)
        }
        if incoming.agent == "claude", agent == "claude" {
            return processClaudeClassicHook(incoming)
        }
        if agent == "codex" || agent == "claude" { self = Self() }
        var report = incoming
        guard report.agent == "antigravity" || report.agent == "grok" else { return report }
        // Initialization callbacks have no session yet and cannot own a pane's state.
        guard report.sessionID != nil else { return nil }
        if report.agent == "antigravity", agent == report.agent, report.isStatusSnapshot,
           let captured = report.capturedAt,
           let newest = [settledAt, latestSnapshotAt, latestWorkStartAt].compactMap({ $0 }).max(), captured < newest {
            return nil
        }
        // Only the parent TUI runs the status callback. In-process child hook payloads
        // may carry a different conversation without any explicit subagent flag.
        if report.agent == "antigravity", agent == report.agent, let session,
           report.sessionID != session, !report.isStatusSnapshot { return nil }
        if report.agent != agent || report.sessionID != session {
            self = Self()
            agent = report.agent
            session = report.sessionID
        }
        if report.beginsTurn {
            turn = report.turnID
            pending.removeAll()
            activeTools.removeAll()
            settled = false
        } else if let current = turn, let reported = report.turnID, current != reported {
            return nil
        } else if turn == nil {
            turn = report.turnID
        }
        if report.agent == "grok", report.turnID == nil {
            report = report.replacingTurnID(turn)
        }
        if report.agent == "antigravity", let captured = report.capturedAt {
            if let settledAt, captured < settledAt { return nil }
            if report.isStatusSnapshot {
                if let latestSnapshotAt, captured < latestSnapshotAt { return nil }
                if let latestWorkStartAt, captured < latestWorkStartAt { return nil }
                latestSnapshotAt = captured
            } else if report.activity == .finished {
                if let latestSnapshotAt, captured < latestSnapshotAt { return nil }
                if let latestWorkStartAt, captured < latestWorkStartAt { return nil }
            }
        }
        let freshStatus = report.agent == "antigravity" && report.isStatusSnapshot
            && report.capturedAt.map { $0 > (settledAt ?? -1) } == true
        switch report.activity {
        case .awaitingInput:
            if report.isStatusSnapshot && settled && !freshStatus { return nil }
            settled = false
            hasWorked = true
            if let request = report.toolRequestID, pending.count < 4096 { pending[request] = report }
        case .working:
            if settled && !report.beginsTurn && !report.isWorkStart && !freshStatus { return nil }
            if !report.isStatusSnapshot || freshStatus { settled = false }
            if report.isWorkStart, let captured = report.capturedAt {
                latestWorkStartAt = max(latestWorkStartAt ?? captured, captured)
            }
            hasWorked = true
            if let call = report.toolCallID {
                if report.isWorkStart {
                    if activeTools.count < 4096 { activeTools[call] = report }
                } else {
                    activeTools.removeValue(forKey: call)
                }
            }
            if !report.isWorkStart, let request = report.toolRequestID,
               !activeTools.values.contains(where: { $0.toolRequestID == request }) {
                pending.removeValue(forKey: request)
            }
            guard pending.isEmpty else { return nil }
        case .ready:
            pending.removeAll()
            activeTools.removeAll()
            hasWorked = false
            settled = false
            turn = nil
            settledAt = report.capturedAt
            latestSnapshotAt = nil
            latestWorkStartAt = nil
        case .finished, .exited:
            pending.removeAll()
            activeTools.removeAll()
            if report.activity == .finished {
                settled = true
                settledAt = report.capturedAt
                if !report.isStatusSnapshot { hasWorked = true }
                // Antigravity emits startup idle snapshots; Grok's idle ping requires an ended turn.
                if report.agent == "antigravity", report.isStatusSnapshot && !hasWorked {
                    report = report.replacingActivity(.ready)
                }
            }
        }
        guard last != report else { return nil }
        last = report
        return report
    }

    private mutating func processClaudeClassicHook(_ report: AgentActivityReport) -> AgentActivityReport? {
        if let captured = report.capturedAt,
           let current = [latestWorkStartAt, settledAt].compactMap({ $0 }).max(), captured < current { return nil }
        guard session == report.sessionID || report.activity == .ready || report.beginsTurn else { return nil }
        switch report.activity {
        case .awaitingInput:
            // An observer report replaces the duplicate classic notification.
            // Other turns and notifications outside the observer still use the classic hook.
            if !turnWaits.isEmpty { return nil }
            if settled && !canContinueAfterStop && report.capturedAt == nil { return nil }
            if !settled || canContinueAfterStop {
                return processIdentifiedTurn(report.replacingTurnID(turn))
            }
            self = Self()
        case .finished:
            guard !settled else { return nil }
            return processIdentifiedTurn(report.replacingTurnID(turn))
        case .ready, .exited:
            self = Self()
        case .working:
            // The standard hook can report a prompt even when the mod is blocked.
            guard report.beginsTurn else { return nil }
            self = Self()
        }
        return report
    }

    private mutating func processIdentifiedTurn(_ report: AgentActivityReport) -> AgentActivityReport? {
        let startsSession = report.activity == .ready && report.turnID == nil
        if agent == report.agent, let captured = report.capturedAt, let latestWorkStartAt,
           captured < latestWorkStartAt,
           report.turnID == nil || report.turnID != turn || report.sessionID != session { return nil }
        if agent != report.agent || session != report.sessionID {
            if agent == report.agent, session != nil, !startsSession, !report.beginsTurn { return nil }
            self = Self()
            agent = report.agent
            session = report.sessionID
        }
        if report.beginsTurn {
            if let id = report.turnID, id == turn { return nil }
        } else if !startsSession, let current = turn, let reported = report.turnID, current != reported {
            return nil
        }

        if startsSession || report.beginsTurn {
            turn = report.turnID
            latestWorkStartAt = report.capturedAt ?? latestWorkStartAt
            settled = false
            settledAt = nil
            canContinueAfterStop = false
            turnWaits.removeAll()
            completedCalls.removeAll()
        } else if turn == nil {
            turn = report.turnID
            if turn != nil { latestWorkStartAt = report.capturedAt ?? latestWorkStartAt }
        }

        if settled && (report.activity == .working || report.activity == .awaitingInput),
           canContinueAfterStop, let captured = report.capturedAt, let settledAt, captured > settledAt {
            settled = false
            canContinueAfterStop = false
        }
        switch report.activity {
        case .awaitingInput:
            guard !settled, turnWaits.count < 4096 else { return nil }
            if let call = report.toolCallID {
                guard !completedCalls.contains(call),
                      !turnWaits.contains(where: { $0.toolCallID == call }) else { return nil }
            }
            turnWaits.append(report.replacingTurnID(report.turnID ?? turn))
        case .working:
            guard !settled else { return nil }
            if let call = report.toolCallID {
                if completedCalls.count < 4096 { completedCalls.insert(call) }
                turnWaits.removeAll { $0.toolCallID == call }
            } else if let tool = report.toolRequestID,
                      let index = turnWaits.lastIndex(where: { $0.toolCallID == nil && $0.toolRequestID == tool }) {
                turnWaits.remove(at: index)
            } else if report.toolRequestID == nil {
                // Older approval hooks can omit metadata. An unkeyed completion
                // cannot resolve an identified request.
                turnWaits.removeAll { $0.toolRequestID == nil && $0.toolCallID == nil }
            }
            guard turnWaits.isEmpty else { return nil }
        case .ready, .finished, .exited:
            if settled, report.turnID != nil, report.activity != .exited {
                if report.isNativeClaudeEvent || report.activity == .ready { canContinueAfterStop = false }
                return nil
            }
            turnWaits.removeAll()
            settled = !startsSession
            settledAt = report.capturedAt
            canContinueAfterStop = report.activity == .finished && !report.isNativeClaudeEvent
        }
        return report
    }
}
