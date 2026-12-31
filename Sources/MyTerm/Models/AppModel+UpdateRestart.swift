import AppKit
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
        let connecting = terminalSessions.values.filter { $0.isStarting || ($0.isRunning && !$0.isTransportAttached) }.count
        return updateRestartBlockingAgentCount + connecting
    }

    var updateRestartRecoveryWarning: String? {
        if !store.globalSettings.restoresAgentSessions {
            return "Agent session restoration is off. Enable it in Settings before scheduling a restart."
        }
        for tab in workspaces.flatMap(\.allTabs) where liveAgentTabs[tab.id] != nil {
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
                guard let session = tab.terminalSession else { continue }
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
