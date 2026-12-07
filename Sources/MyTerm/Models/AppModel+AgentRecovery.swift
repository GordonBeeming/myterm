import Foundation
import MyTermCore
import MyTermPlatform

/// Bringing an agent conversation back after MyTerm restarts.
///
/// Agent hooks report a conversation identifier through `AgentActivityMarker` while the agent runs.
/// MyTerm saves it beside the pane's working directory and scrollback, so the pane can re-enter that
/// conversation on the next launch instead of returning to a bare prompt.
extension AppModel {
    /// Notes that a conversation ended, notifying only when it was not already noted.
    func retireAgentSession(_ sessionID: String, forTab tabID: TabID) {
        guard retiredAgentSessions[tabID]?.contains(sessionID) != true else { return }
        retiredAgentSessions[tabID, default: []].insert(sessionID)
    }

    /// The command that re-enters this pane's saved agent conversation, if it has one.
    func agentResumeCommand(
        for session: TerminalSession,
        name: String?,
        settings: TerminalPreferences
    ) -> String? {
        guard settings.restoresAgentSessions,
              let handle = session.agentSession else { return nil }
        return AgentSessionResume.command(for: handle, name: name)
    }

    func manualAgentRecoveryNotice(for handle: AgentSessionHandle?) -> String? {
        guard let handle, let command = AgentSessionResume.manualCommand(for: handle) else { return nil }
        return "MyTerm kept the saved conversation. Run this command at the shell prompt in its original directory to resume it.\n\(command)"
    }

    func enabledManualAgentRecoveryNotice(for sessionID: TerminalSessionID) -> String? {
        for workspace in store.workspaces {
            guard let session = workspace.allTabs.lazy.compactMap(\.terminalSession)
                .first(where: { $0.id == sessionID }) else { continue }
            guard session.agentSession?.resumeDispatchFailed == true,
                  (try? store.resolvedSettings(for: workspace.id))?.restoresAgentSessions == true else { return nil }
            return manualAgentRecoveryNotice(for: session.agentSession)
        }
        return nil
    }

    func recordAgentResumeDispatchFailure(
        _ handle: AgentSessionHandle,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        guard handle.agent == "codex" || handle.agent == "grok",
              let terminal = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession,
              terminal.id == sessionID, terminal.agentSession == handle else { return }
        updateAgentSession(
            handle.recordingResumeDispatchFailure(),
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            current: handle
        )
    }

    func recordAgentSession(
        _ report: AgentActivityReport,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID,
        isRestoration: Bool = false,
        turnMayBeActive: Bool = false
    ) {
        guard let terminal = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
            .terminalSession, terminal.id == sessionID else { return }

        let handle: AgentSessionHandle?
        switch report.activity {
        case .exited:
            // Shutting down hangs up every agent, and none of them chose to end its conversation.
            guard !isSystemPoweringOff, !isExitOfAnotherConversation(report, in: terminal) else { return }
            if let saved = terminal.agentSession {
                retireAgentSession(saved.sessionID, forTab: tabID)
            }
            handle = nil
        case .ready, .working, .finished, .awaitingInput:
            let continued = terminal.agentSession.flatMap {
                $0.agent == report.agent && $0.sessionID == report.sessionID ? $0 : nil
            }
            guard let reported = AgentSessionHandle(
                agent: report.agent, sessionID: report.sessionID,
                workingDirectory: report.workingDirectory ?? continued?.workingDirectory,
                codexLauncher: report.codexLauncher ?? continued?.codexLauncher,
                claudeConfiguration: report.claudeConfiguration ?? continued?.claudeConfiguration,
                antigravityRoute: report.antigravityRoute ?? continued?.antigravityRoute
            ),
                  AgentSessionResume.canResume(reported) || reported.requiresManualRecovery else { return }
            // Moving to another conversation puts the current one in the left set. A rejoined one
            // comes back out only with its first turn, not with the SessionStart that rejoined it,
            // so that a SessionEnd still in flight from its earlier life cannot end its new one.
            if report.activity != .ready {
                if retiredAgentSessions[tabID]?.contains(reported.sessionID) == true {
                    retiredAgentSessions[tabID]?.remove(reported.sessionID)
                }
            }
            if let current = terminal.agentSession,
               current.agent != reported.agent || current.sessionID != reported.sessionID {
                retireAgentSession(current.sessionID, forTab: tabID)
            }
            if isRestoration, continued?.resumeDispatchFailed == true {
                handle = reported.recordingResumeDispatchFailure()
            } else {
                handle = reported
            }
        }

        if !isRestoration { pendingInitialAgentResumes.removeValue(forKey: sessionID) }

        // A SessionStart is a run beginning, even for a conversation the pane already holds, such
        // as one rejoined before the app heard the last run end.
        // Only a transition starts a run: a SessionStart, another conversation or agent, or no run
        // yet. A report that fills in the folder or launcher of the same conversation does not.
        let sameConversation = handle.map { handle in
            terminal.agentSession?.agent == handle.agent && terminal.agentSession?.sessionID == handle.sessionID
        } ?? false
        // A report replayed from a saved screen is not a run starting: after a relaunch it would
        // name a run the server may already have seen finish, and bring it back.
        //
        // A SessionStart for the conversation the pane already holds, while a turn may be running,
        // is the agent compacting its context, not a new run: the hook does not say which, so a
        // turn in progress is taken as the sign. A real rejoin comes after the last turn ended.
        let compacting = sameConversation && turnMayBeActive
        let startsARun = handle != nil && !isRestoration && ((report.activity == .ready && !compacting)
            || agentRunIDs[tabID] == nil || !sameConversation)
        if startsARun { agentRunIDs[tabID] = UUID().uuidString }
        updateAgentSession(
            handle,
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            current: terminal.agentSession
        )
        if handle?.resumeDispatchFailed != true,
           let notice = manualAgentRecoveryNotice(for: terminal.agentSession) {
            dismissManualAgentRecoveryNotice(notice, sessionID: sessionID)
        }
        if startsARun, handle == terminal.agentSession {
            // The handle did not change, so nothing above published the new run.
            syncServerRestoreCommand(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
        }
    }

    /// Whether a report is about a conversation the pane has already left.
    ///
    /// Hooks are separate processes and their markers are forwarded asynchronously, so a report can
    /// land after the conversation it belongs to has ended or been replaced. Acting on it would put
    /// the cook back and save a handle for the wrong conversation. A report carrying a session id
    /// this pane has retired or superseded this run is dropped whatever its event, with one
    /// exception: a SessionStart for such an id while the pane has no live agent is the user
    /// rejoining that conversation (`claude --resume`), and it establishes it again. A SessionStart
    /// for an id the pane has never seen is a new conversation and always goes through.
    ///
    /// A report carries no lifecycle identity: it is terminal bytes a hook wrote, and the hook knows
    /// only the session id. So a rejoined id stays in the left set until the new life's first turn
    /// reports, and a SessionEnd that lands in between is taken for the earlier life's and dropped.
    /// If it was in fact the new life's, an agent that started and ended within one report, the
    /// pane keeps a handle that resumes into a prompt, which is the safe way to be wrong.
    func isReportOfALeftConversation(
        _ report: AgentActivityReport,
        tabID: TabID,
        in terminal: TerminalSession
    ) -> Bool {
        if isExitOfAnotherConversation(report, in: terminal) { return true }
        let left = retiredAgentSessions[tabID, default: []]
        // While a rejoined conversation waits for its first turn, an end that could not say which
        // conversation it is about is taken for the earlier life's, like one that names it.
        if report.activity == .exited, report.sessionID == nil,
           let saved = terminal.agentSession, left.contains(saved.sessionID) {
            return true
        }
        guard let sessionID = report.sessionID, left.contains(sessionID) else { return false }
        switch report.activity {
        case .ready:
            return liveAgentTabs[tabID] != nil
        case .working, .finished, .awaitingInput:
            // The rejoined conversation's first turn, and only from the agent that holds it: the
            // same id under another agent's name is not that turn.
            guard let reported = AgentSessionHandle(agent: report.agent, sessionID: sessionID) else { return true }
            return terminal.agentSession?.agent != reported.agent || terminal.agentSession?.sessionID != reported.sessionID
        case .exited:
            return true
        }
    }

    /// Whether an exit report is about a conversation the pane no longer holds.
    ///
    /// Only the agent holding the pane's saved conversation can retire it: a second agent in the
    /// same pane cannot discard the first one's session, and a SessionEnd that arrives late, after
    /// the pane has already moved to another conversation, says nothing about the one it is in now.
    /// A pane with no saved conversation has nothing such a report could be wrong about.
    func isExitOfAnotherConversation(_ report: AgentActivityReport, in terminal: TerminalSession) -> Bool {
        guard report.activity == .exited, let saved = terminal.agentSession else { return false }
        return saved.agent != report.agent
            || (report.sessionID != nil && report.sessionID != saved.sessionID)
    }

    /// Retires everything a pane's agent left behind when it went without its own hook saying so:
    /// the cook, the agent, the saved conversation, and the name the tab took from it.
    func forgetAgent(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        forgetAgentAttention(forTab: tabID)
        forgetAgentPresence(forTab: tabID)
        forgetAgentSession(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID)
    }

    /// Retires the live agent of a pane whose shell was taken away, but keeps its conversation and
    /// name so the next launch resumes it. A hang-up, a forced kill or a system shutdown ends the
    /// shell without the agent ever deciding to leave its conversation.
    func retireAgentKeepingConversation(forTab tabID: TabID) {
        forgetAgentAttention(forTab: tabID)
        forgetAgentPresence(forTab: tabID)
    }

    /// Whether a shell ended because something stopped it rather than because it exited. A nil
    /// status means the helper had to kill it; otherwise the raw wait status carries any signal.
    nonisolated static func shellWasStopped(exitCode: Int32?) -> Bool {
        guard let exitCode else { return true }
        return exitCode & 0x7f != 0
    }

    /// Marks the rest of this launch as a system power-off, so the hang-ups it brings keep every
    /// saved conversation. A cancelled shutdown never says so, so the mark lapses on its own.
    func systemWillPowerOff() {
        isSystemPoweringOff = true
        powerOffResetTask?.cancel()
        powerOffResetTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(300)) } catch { return }
            self?.isSystemPoweringOff = false
        }
    }

    /// Drops the saved conversation of a pane that has nothing running in it, and the name that
    /// went with it.
    ///
    /// A pane sitting at its shell prompt has already left its agent, so restoring it would resume
    /// work the user finished, and naming its tab after that work would say the wrong thing about a
    /// pane that is back at a prompt. Panes are checked on the way out, when the answer is final.
    func forgetAgentSessionOfIdlePane(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        // A shell that was stopped, or one ending in a shutdown, still holds a conversation to resume.
        guard !isSystemPoweringOff, !stoppedShellSessions.contains(sessionID),
              let process = terminalSessions[sessionID],
              process.activeForegroundProcessName == nil else { return }
        guard tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
            .terminalSession?.agentSession?.requiresManualRecovery != true else { return }
        // exec can replace the shell without creating a separate foreground group. A live hook
        // identity is stronger evidence than the absence of a separate process name.
        guard !process.isRunning || liveAgentTabs[tabID] == nil else { return }
        forgetAgentSession(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID)
    }

    private func forgetAgentSession(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        guard let terminal = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
            .terminalSession,
            terminal.id == sessionID,
            terminal.agentSession?.resumeDispatchFailed != true,
            terminal.agentSession != nil || terminal.agentTitle != nil else { return }

        if let saved = terminal.agentSession {
            retireAgentSession(saved.sessionID, forTab: tabID)
        }
        updateAgentSession(
            nil,
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            current: terminal.agentSession
        )
        forgetAgentTitle(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
    }

    func updateAgentSession(
        _ handle: AgentSessionHandle?,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        current: AgentSessionHandle?
    ) {
        if handle == nil { agentRunIDs[tabID] = nil }
        // Hooks report several times a turn. Writing only real changes keeps that off the disk.
        guard handle != current else { return }
        perform {
            try store.updateTerminalAgentSession(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                agentSession: handle
            )
        }
        syncServerRestoreCommand(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
    }

    /// Tells the terminal's server where to bring this pane back and what to run there if its shell
    /// is lost, such as in a restart, so the pane returns without anyone opening the app. It follows
    /// the same rule as a pane restored by the app: the setting must allow it, and the conversation
    /// belongs to its own folder, so a folder that is gone leaves nothing to resume.
    func syncServerRestoreCommand(workspaceID: WorkspaceID, tabGroupID: TabGroupID, tabID: TabID) {
        guard let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID) else { return }
        syncServerRestoreCommand(tab: tab, workspaceID: workspaceID)
    }

    func syncServerRestoreCommand(tab: Tab, workspaceID: WorkspaceID) {
        guard let session = tab.terminalSession,
              let process = terminalSessions[session.id] else { return }
        var command: String?
        var directory: URL?
        if let settings = try? store.resolvedSettings(for: workspaceID), settings.restoresAgentSessions,
           let handle = session.agentSession {
            let resume = agentResumeCommand(for: session, name: tab.customTitle, settings: settings)
            if let saved = handle.workingDirectory, resume != nil || handle.requiresManualRecovery {
                if let valid = validDirectory(saved) {
                    (command, directory) = (resume, valid)
                }
            } else if handle.workingDirectory == nil {
                command = resume
            }
        }
        // A pane with nothing to resume still comes back where it was.
        if directory == nil {
            directory = session.workingDirectory.flatMap(validDirectory)
        }
        process.setRestoreCommand(command, directory: directory, rearmID: command == nil ? nil : agentRunIDs[tab.id])
    }
}
