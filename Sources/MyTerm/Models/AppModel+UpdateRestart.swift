import AppKit
import Observation
import MyTermCore
import MyTermPlatform
import OSLog

extension AppModel {
    /// Saving is synchronous; slow trust checks run off the main actor before termination is approved.
    func prepareUpdateQuitProcess(relaunch: Bool) async throws -> Process? {
        persistBrowserURLs()
        persistTerminalSnapshots()
        guard !store.isPersistenceSuspended else {
            throw NSError(domain: "MyTermUpdate", code: 2, userInfo: [NSLocalizedDescriptionKey: "Resolve the workspace recovery error before updating."])
        }
        try store.save()
        let helper = try await updates.preparedRestartProcess(relaunch: relaunch)
        if updates.stagedUpdate?.channel == .stable, needsProductionRelayBeforeStable {
            throw NSError(domain: "MyTermUpdate", code: 3, userInfo: [
                NSLocalizedDescriptionKey: Self.productionRelayBeforeStableMessage
            ])
        }
        return helper
    }

    /// Reading a tab clears finished indicators, but working and unanswered questions survive.
    /// Count all workspaces, including tabs and panes that are not currently visible.
    var updateRestartBlockingAgentCount: Int {
        workspaces.flatMap(\.allTabs).filter {
            // Another server's agents are not touched by restarting this Mac's.
            guard $0.serverID == nil else { return false }
            guard agentAttention[$0.id] == .working || agentAttention[$0.id] == .awaitingInput else { return false }
            // An ended terminal cannot hold up restart. A missing foreground name alone is
            // ambiguous: an agent can replace the shell with exec and still be working.
            if let sessionID = $0.terminalSession?.id,
               let process = terminalSessions[sessionID], !process.isRunning {
                return false
            }
            return true
        }.count
    }

    /// What holds up restarting an owner that cannot report agent state itself: the agents the app
    /// knows are busy, and every pane still connecting or replaying, whose state is not yet known.
    var legacyRestartBlockingCount: Int {
        let connecting = terminalSessions.values.filter {
            !($0 is RemoteTerminalSession) && ($0.isStarting || ($0.isRunning && !$0.isTransportAttached))
        }.count
        return updateRestartBlockingAgentCount + connecting
    }

    var updateRestartRecoveryWarning: String? {
        if !store.globalSettings.restoresAgentSessions {
            return "Agent session restoration is off. Enable it in Settings before scheduling a restart."
        }
        for tab in workspaces.flatMap(\.allTabs) where tab.serverID == nil && liveAgentTabs[tab.id] != nil {
            switch resumeProblem(for: tab.terminalSession) {
            case .noSavedSession:
                return "Some detected agents have not reported a resumable conversation. Automatic restart is unavailable until they do."
            case .folderMissing:
                return "An agent’s recovery directory is missing. Restore that directory before scheduling a restart."
            case .restorationOff, nil:
                continue
            }
        }
        return nil
    }

    /// Why the agent in this terminal could not be resumed, judged from what is saved for it.
    func resumeProblem(for session: TerminalSession?) -> RestartResumeProblem? {
        guard let session, let handle = session.agentSession, AgentSessionResume.canResume(handle) else {
            return .noSavedSession
        }
        guard let directory = handle.workingDirectory ?? session.workingDirectory,
              validDirectory(directory) != nil else { return .folderMissing }
        return nil
    }

    // MARK: Older versions

    /// Whether anything is still on an earlier version, so a check that finds no newer release
    /// still shows the window that lists it.
    func hasSessionsOnAnEarlierVersion() async -> Bool {
        let older = OlderVersionsModel(sources: olderVersionSources())
        await older.refresh()
        return older.hasLeftovers
    }

    /// What the list of things still on an earlier version reads and does.
    func olderVersionSources() -> OlderVersionsModel.Sources? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return nil }
        let restarter = engine.serverRestarter
        return OlderVersionsModel.Sources(
            status: {
                guard case .status(let status) = try await restarter.send(.status) else { return nil }
                return status
            },
            conversations: { [weak self] in
                guard let session = self?.conversations.session else { return [] }
                return try await session.list()
            },
            tabs: { [weak self] in self?.olderVersionTabs() ?? [:] },
            move: { try await restarter.move($0) },
            conversationsArePartial: { [weak self] in self?.conversations.session?.conversationsTruncated ?? false }
        )
        #else
        return nil
        #endif
    }

    /// The tabs on this Mac, by what the server calls what they show.
    func olderVersionTabs() -> [OlderVersionRow.Target: RestartTabRef] {
        var found: [OlderVersionRow.Target: RestartTabRef] = [:]
        for workspace in workspaces {
            for tab in workspace.allTabs where tab.serverID == nil {
                let session = tab.terminalSession.flatMap(serverSessionID)
                let ref = RestartTabRef(
                    workspaceID: workspace.id, tabID: tab.id, workspaceName: workspace.displayTitle,
                    tabName: tab.customTitle ?? tab.automaticDisplayTitle, serverSession: session
                )
                if let session { found[.terminal(session)] = ref }
                if let conversation = tab.conversationSession?.conversationID {
                    found[.conversation(conversation)] = ref
                }
            }
        }
        return found
    }

    // MARK: Restart report

    func connectRestartReporting() {
        updates.restartInventory = { [weak self] in self?.restartInventory() ?? RestartInventory() }
        updates.restartEvidence = { [weak self] since in self?.restartEvidence(since: since) ?? [] }
        updates.restartFinishedWithProblems = { [weak self] report in self?.announceRestartProblems(report) }
    }

    /// Every agent in every workspace, and the tabs still connecting. Conversation tabs have no
    /// terminal, so they are never counted.
    func restartInventory() -> RestartInventory {
        var inventory = RestartInventory()
        for workspace in workspaces {
            let restores: Bool
            do { restores = try store.resolvedSettings(for: workspace.id).restoresAgentSessions }
            catch { restores = store.globalSettings.restoresAgentSessions }
            for tab in workspace.allTabs {
                guard tab.serverID == nil, let session = tab.terminalSession else { continue }
                let process = terminalSessions[session.id]
                let ref = RestartTabRef(
                    workspaceID: workspace.id, tabID: tab.id, workspaceName: workspace.displayTitle,
                    tabName: tab.customTitle ?? tab.automaticDisplayTitle,
                    serverSession: serverSessionID(for: session)
                )
                if let process, process.isStarting || (process.isRunning && !process.isTransportAttached) {
                    inventory.connecting.append(ref)
                }
                // A shell that has ended holds no agent, unless something stopped it.
                if let process, !process.isRunning, !process.isStarting,
                   !stoppedShellSessions.contains(session.id) { continue }
                let present = liveAgentTabs[tab.id].flatMap(AgentIdentity.init(agentName:)) ?? foregroundAgentTabs[tab.id]
                // A saved conversation that has to be resumed by hand is not one the restart brings back.
                let saved = session.agentSession.flatMap {
                    $0.requiresManualRecovery ? nil : AgentIdentity(agentName: $0.agent)
                }
                guard let agent = present ?? saved else { continue }
                // Saved by a tab that has not been opened since: the server holds nothing to bring back.
                guard present != nil || process != nil || ref.serverSession != nil else { continue }
                let activity: ServerRestartActivity? = switch agentAttention[tab.id] {
                case .working: .working
                case .awaitingInput: .awaitingInput
                default: nil
                }
                inventory.connecting.removeAll { $0.tabID == tab.id }
                inventory.agents.append(RestartExpectedAgent(
                    tab: ref, agent: agent,
                    problem: restores ? resumeProblem(for: session) : .restorationOff,
                    activity: activity, activitySince: activity == nil ? nil : agentLastChangeDates[tab.id]
                ))
            }
        }
        return inventory
    }

    private func serverSessionID(for session: TerminalSession) -> UUID? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return nil }
        do { return try engine.serverSessionID(paneID: session.id.rawValue) }
        catch {
            // The row is still listed from what the app knows; only the server's news is lost.
            Logger(subsystem: "com.gordonbeeming.myterm", category: "server-restart")
                .error("Could not read a tab’s server session: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }

    func restartEvidence(since: Date) -> Set<TabID> {
        Set(agentHookReportDates.filter { $0.value >= since && liveAgentTabs[$0.key] != nil }.keys)
    }

    private func announceRestartProblems(_ report: RestartReport) {
        let visible = isRestartWindowVisible?() ?? (updateWindow?.isVisible == true)
        guard !visible else { return }
        let needs = report.problemCount
        agentNotificationPoster.postRestartResult(
            title: report.headline,
            body: "\(needs) \(needs == 1 ? "needs" : "need") a look"
        )
    }

    /// Brings the tab a restart row names to the front.
    func showRestartTab(_ tab: RestartTabRef) {
        revealTab(tab.tabID, in: tab.workspaceID)
        NSApplication.shared.windows
            .first { $0 !== updateWindow && $0.canBecomeMain && $0.isVisible }?
            .makeKeyAndOrderFront(nil)
    }

    private func restartRetry(for tab: RestartTabRef) -> (process: any TerminalProcessSession, command: String, directory: URL)? {
        guard let found = self.tab(workspaceID: tab.workspaceID, tabID: tab.tabID),
              let session = found.terminalSession, let handle = session.agentSession,
              resumeProblem(for: session) == nil,
              let directory = (handle.workingDirectory ?? session.workingDirectory).flatMap(validDirectory),
              let command = AgentSessionResume.command(for: handle, name: found.customTitle),
              let process = terminalSessions[session.id],
              process.isRunning, !process.isStarting, process.isTransportAttached,
              // The agent that ran before the restart is still listed as live here until another
              // reports, so only what holds the terminal now says whether one is running.
              process.activeForegroundProcessName == nil else { return nil }
        return (process, command, directory)
    }

    private func tab(workspaceID: WorkspaceID, tabID: TabID) -> Tab? {
        workspaces.first { $0.id == workspaceID }?.allTabs.first { $0.id == tabID }
    }

    /// Whether Try Again may be offered: a saved conversation, its folder, and a tab at its prompt.
    func canRetryRestart(_ tab: RestartTabRef) -> Bool { restartRetry(for: tab) != nil }

    func retryRestart(_ tab: RestartTabRef) {
        guard let retry = restartRetry(for: tab) else { return }
        let runID = UUID().uuidString
        guard retry.process.retryRestoreCommand(retry.command, directory: retry.directory, rearmID: runID) else { return }
        agentRunIDs[tab.tabID] = runID
        // What the failed run reported says nothing about this one.
        agentHookReportDates[tab.tabID] = nil
        updates.recordRestartRetry(tab.tabID)
    }

    func waitToRestartAfterUpdate(
        sleep: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        restart: (@MainActor () -> Void)? = nil
    ) {
        guard updates.canRestartAfterUpdate, updateRestartRecoveryWarning == nil else { return }
        cancelUpdateRestart()
        waitsToRestartAfterUpdate = true
        updateRestartTask = Task { @MainActor [weak self] in
            // Let the final hook finish recording its recovery metadata before terminating.
            while !Task.isCancelled {
                do { try await sleep() }
                catch { return }
                guard !Task.isCancelled, let self, self.waitsToRestartAfterUpdate else { return }
                if self.updates.installation == .running { continue }
                guard self.updates.canRestartAfterUpdate else {
                    self.cancelUpdateRestart()
                    return
                }
                if self.updateRestartRecoveryWarning != nil {
                    self.cancelUpdateRestart()
                    return
                }
                if self.updateRestartBlockingAgentCount == 0 {
                    if let restart {
                        self.cancelUpdateRestart()
                        restart()
                    } else {
                        self.restartAfterUpdate()
                    }
                    return
                }
            }
        }
    }

    func cancelUpdateRestart() {
        waitsToRestartAfterUpdate = false
        updateRestartTask?.cancel()
        updateRestartTask = nil
    }

    /// Save the current workspace and launch a verified handoff that waits for this process to quit before reopening.
    func restartAfterUpdate() {
        guard updates.canRestartAfterUpdate else { return }
        cancelUpdateRestart()
        updateRestartError = nil
        Task { @MainActor in
            do {
                let staged = try await prepareUpdateQuitProcess(relaunch: true)
                // LaunchServices must see the old process exit first, otherwise it can activate the
                // running copy. Positional arguments keep bundle paths out of shell source.
                let helper: Process
                if let staged { helper = staged }
                else {
                    helper = Process()
                    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
                    helper.arguments = [
                        "-c",
                        "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open -n \"$2\"",
                        "myterm-restart", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path
                    ]
                }
                helper.standardInput = FileHandle.nullDevice
                helper.standardOutput = FileHandle.nullDevice
                helper.standardError = FileHandle.nullDevice
                try helper.run()
                isRestartingAfterUpdate = true
                // The normal app delegate path captures scrollback, saves conversations and flushes
                // the workspace before detaching persistent terminal sessions.
                NSApp.terminate(nil)
                // A cancelled termination returns. Do not leave a helper that relaunches on a later quit.
                isRestartingAfterUpdate = false
                if helper.isRunning { helper.terminate() }
                updateRestartError = "The restart was cancelled."
            } catch {
                updateRestartError = "Could not schedule the restart: \(error.localizedDescription)"
            }
        }
    }
}

/// Follows what is still on an earlier version while the window shows it, and moves it on request.
@MainActor @Observable
final class OlderVersionsModel {
    struct Sources {
        /// Nil when the server does not answer status requests.
        var status: @MainActor () async throws -> ServerRestartStatus?
        var conversations: @MainActor () async throws -> [ConversationSummary]
        var tabs: @MainActor () -> [OlderVersionRow.Target: RestartTabRef]
        var move: @MainActor (ServerMoveRequest) async throws -> ServerMoveAnswer
        /// Whether the last list of conversations left some out.
        var conversationsArePartial: @MainActor () -> Bool = { false }
    }

    /// A move waiting for the person to accept what it loses.
    struct PendingMove: Equatable {
        let request: ServerMoveRequest
        /// The tab being moved, or nil for all of them.
        let tab: String?
        let question: String
        let warning: String
        fileprivate let accepting: Set<Acceptance>
    }

    /// A yes covers the tab it was asked about, for the reason it was asked about.
    fileprivate struct Acceptance: Hashable {
        let target: OlderVersionRow.Target
        let reason: ServerStayingReason
    }

    private(set) var list: OlderVersionList?
    private(set) var pendingMove: PendingMove?
    private(set) var problem: String?
    private(set) var isMoving = false
    /// So that a move the server refused does not ask the same question again.
    private var accepted: Set<Acceptance> = []
    private var conversations: [ConversationSummary] = []
    @ObservationIgnored private let sources: Sources?
    @ObservationIgnored private static let log = Logger(subsystem: "com.gordonbeeming.myterm",
                                                        category: "server-restart")

    init(sources: Sources?) {
        self.sources = sources
    }

    func follow(every interval: Duration = .seconds(2)) async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: interval) }
            catch { return }
        }
    }

    var hasLeftovers: Bool { list.map { !$0.rows.isEmpty || $0.unlisted > 0 } ?? false }

    func refresh() async {
        guard let sources else { return }
        var conversationsUnknown = false
        do {
            conversations = try await sources.conversations()
        } catch {
            // What was last listed still stands, and nothing may be called all current meanwhile.
            conversationsUnknown = true
            Self.log.debug("Could not list conversations: \(error.localizedDescription, privacy: .public)")
        }
        do {
            guard let status = try await sources.status() else {
                list?.isStale = true
                return
            }
            list = OlderVersionList(
                terminals: status.held, heldConversations: status.heldConversations,
                conversations: conversations, tabs: sources.tabs(), total: status.heldTotal,
                trouble: status.trouble, didNotLeave: status.didNotLeave,
                conversationsUnknown: conversationsUnknown, isPartial: sources.conversationsArePartial()
            )
        } catch {
            // The server can be restarting or updating; the last list stays until it answers.
            list?.isStale = true
            Self.log.debug("Could not ask what is on an earlier version: \(error.localizedDescription, privacy: .public)")
        }
    }

    func requestMove(_ row: OlderVersionRow) async {
        let acceptance = Acceptance(target: row.target, reason: row.reason)
        guard !accepted.contains(acceptance) else {
            await move(row.moveRequest, tab: row.title)
            return
        }
        pendingMove = PendingMove(
            request: row.moveRequest, tab: row.title, question: "Move \(row.title) now?",
            warning: Self.warning(for: [row.reason], where: "this tab"), accepting: [acceptance]
        )
    }

    /// Always asks: it reaches tabs nobody has looked at here.
    func requestMoveAll() {
        guard let list else { return }
        let rows = list.rows.filter { $0.reason.canMoveNow }
        guard !rows.isEmpty else { return }
        let reasons = Set(rows.map(\.reason))
        let count = rows.count == 1 ? "1 tab" : "\(rows.count) tabs"
        var sessions: [UUID] = [], conversations: [String] = []
        for row in rows {
            switch row.target {
            case .terminal(let id): sessions.append(id)
            case .conversation(let id): conversations.append(id)
            }
        }
        pendingMove = PendingMove(
            request: .listed(sessions: sessions, conversations: conversations), tab: nil,
            question: "Move \(count) now?",
            warning: Self.warning(for: reasons, where: rows.count == 1 ? "this tab" : "these tabs"),
            accepting: Set(rows.map { Acceptance(target: $0.target, reason: $0.reason) })
        )
    }

    private static func warning(for reasons: Set<ServerStayingReason>, where place: String) -> String {
        let unsent = "Anything typed but not sent in \(place) will be lost."
        return reasons.contains(.screenIncomplete) ? unsent + " Some screen history will be lost too." : unsent
    }

    /// - Parameter asked: The move the alert was showing; without it, the one still pending.
    func confirmMove(_ asked: PendingMove? = nil) async {
        guard let pending = asked ?? pendingMove else { return }
        pendingMove = nil
        accepted.formUnion(pending.accepting)
        await move(pending.request, tab: pending.tab)
    }

    func cancelMove() {
        pendingMove = nil
    }

    private func move(_ request: ServerMoveRequest, tab: String?) async {
        guard let sources, !isMoving else { return }
        isMoving = true
        defer { isMoving = false }
        problem = nil
        do {
            let answer = try await sources.move(request)
            if let error = answer.error {
                problem = error
            } else if let tab,
                      let refused = ((answer.sessions ?? []) + (answer.conversations ?? [])).first(where: { $0.staying != nil }) {
                problem = "\(tab) wasn’t moved. \(ServerStayingReason(code: refused.staying).sentence)"
            }
        } catch {
            problem = "Could not move \(tab ?? "them"): \(error.localizedDescription)"
        }
        await refresh()
    }
}
