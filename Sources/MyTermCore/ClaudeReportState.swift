/// What a Claude pane shows, from two sources that can arrive in any order.
///
/// The activity mod sends snapshots: the whole turn's state, numbered within the turn. While a
/// turn it observes is running, it is the only source for waits and its highest number wins.
/// Classic hooks cover everything else: a Claude without the mod, a turn the mod could not
/// observe, and a `Stop` whose stop hook may still continue the turn.
///
/// Every report states the whole situation rather than one change to it, so a report captured
/// before one already taken describes the past and is dropped.
struct ClaudeReportState: Sendable {
    private(set) var session: String?
    private var floor: Double?
    private var shown: AgentActivityReport?

    private var turn: String?
    private var sequence = 0
    private var snapshot: AgentActivityReport?
    /// The observed turn has not reported its own end.
    private var live = false
    private var observedAt: Double?
    /// A classic `Stop` inside an observed turn. A stop hook can still send Claude back to work,
    /// which a snapshot captured after it shows.
    private var stop: AgentActivityReport?

    private var classicWait: AgentActivityReport?
    private var classicSettled = false

    /// Enough to rebuild the pane's state in a filter that saw none of this.
    var restoration: [AgentActivityReport] {
        if live, let snapshot { return [snapshot] + (stop.map { [$0] } ?? []) }
        return classicWait.map { [$0] } ?? []
    }

    mutating func observe(_ report: AgentActivityReport) -> AgentActivityReport? {
        // An older mod sent single events, which could overtake each other. Without a sequence
        // they cannot be ordered, so its pane runs on the classic hooks.
        guard let reportSession = report.sessionID, let reportTurn = report.turnID,
              let number = report.observerSequence else { return nil }
        if snapshot != nil, reportSession == session, reportTurn == turn {
            guard live, number > sequence else { return nil }
        } else {
            // Another turn or conversation. Its start, or any report captured after everything
            // already taken, replaces the current one; a straggler from an earlier turn does not.
            guard isCurrent(report) else { return nil }
            begin(session: reportSession)
            turn = reportTurn
            live = true
        }
        sequence = number
        snapshot = report
        observedAt = Self.latest(observedAt, report.capturedAt)
        raiseFloor(report)
        switch report.activity {
        case .finished, .ready, .exited:
            live = false
            stop = nil
        case .working, .awaitingInput:
            if let stop, Self.provably(report, after: stop.capturedAt) { self.stop = nil }
        }
        return show(live ? stop ?? report : report)
    }

    mutating func classic(_ report: AgentActivityReport) -> AgentActivityReport? {
        if let captured = report.capturedAt, let floor, captured < floor { return nil }
        let sameSession = report.sessionID == session
        // Only a session start or a new prompt moves the pane to another conversation. Anything
        // else from a conversation it doesn't hold is a straggler, or another Claude's report.
        if session != nil, let reported = report.sessionID, reported != session,
           report.activity == .awaitingInput || report.activity == .finished {
            return nil
        }
        if live {
            switch report.activity {
            case .awaitingInput:
                // The mod sees the same notification and reports the dialog in its snapshot.
                return nil
            case .finished:
                guard sameSession, Self.provably(report, after: observedAt) else { return nil }
                // A repeated Stop shows nothing new, but the newest one is the barrier that older
                // reports must be captured after.
                if let stop, !Self.provably(report, after: stop.capturedAt) { return nil }
                stop = report
                raiseFloor(report)
                return show(report)
            case .working where !report.beginsTurn:
                return nil
            case .ready where sameSession:
                // The same conversation's SessionStart mid-turn (compaction does this) doesn't
                // stop Claude working; the turn's own end still comes from the mod.
                return nil
            case .working, .ready, .exited:
                break
            }
        }
        switch report.activity {
        case .awaitingInput:
            if !sameSession { begin(session: report.sessionID) }
            classicWait = report
            classicSettled = false
        case .finished:
            if !sameSession { begin(session: report.sessionID) }
            guard !classicSettled else {
                raiseFloor(report)
                return nil
            }
            classicWait = nil
            classicSettled = true
        case .working, .ready, .exited:
            begin(session: report.sessionID)
        }
        raiseFloor(report)
        return show(report)
    }

    private func isCurrent(_ report: AgentActivityReport) -> Bool {
        guard let captured = report.capturedAt else { return report.beginsTurn }
        return floor.map { captured >= $0 } ?? true
    }

    /// Starts over for a new turn or conversation. What was taken and shown still stands, so
    /// a straggler cannot reappear and a repeat is not shown twice.
    private mutating func begin(session: String?) {
        let (floor, shown) = (self.floor, self.shown)
        self = Self()
        self.session = session
        self.floor = floor
        self.shown = shown
    }

    private mutating func raiseFloor(_ report: AgentActivityReport) {
        floor = Self.latest(floor, report.capturedAt)
    }

    private mutating func show(_ report: AgentActivityReport) -> AgentActivityReport? {
        // A new turn is passed on even when the pane already shows working: whoever caches the
        // latest report (the session host, for reattach) must not keep the turn it replaced.
        if !report.beginsTurn, let shown, shown.activity == report.activity, shown.sessionID == report.sessionID,
           shown.turnID == nil || report.turnID == nil || shown.turnID == report.turnID {
            return nil
        }
        shown = report
        return report
    }

    private static func latest(_ current: Double?, _ candidate: Double?) -> Double? {
        guard let candidate else { return current }
        return max(current ?? candidate, candidate)
    }

    /// A missing capture time proves nothing about order.
    private static func provably(_ report: AgentActivityReport, after time: Double?) -> Bool {
        guard let captured = report.capturedAt, let time else { return false }
        return captured > time
    }
}
