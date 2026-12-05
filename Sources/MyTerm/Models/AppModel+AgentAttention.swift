import Foundation
import MyTermCore

/// The cook that sits beside a tab, and the banner that goes with it.
///
/// Agents report through `AgentActivityMarker`, so this reflects the agent itself rather than
/// terminal output. Reading a tab is what quietens it.
extension AppModel {
    func agentAttention(forTab tabID: TabID) -> AgentActivity? {
        agentAttention[tabID]
    }

    /// One cook for a whole workspace row. The most urgent tab decides what the row shows.
    func agentAttention(forWorkspace workspaceID: WorkspaceID) -> AgentActivity? {
        guard !agentAttention.isEmpty,
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            return nil
        }
        return AgentActivity.mostUrgent(of: workspace.allTabs.compactMap { agentAttention[$0.id] })
    }

    func recordAgentActivity(
        _ report: AgentActivityReport,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        isRestoration: Bool = false
    ) {
        // Before the duplicate checks: a long turn that repeats itself is still a terminal in use.
        // A restoration report replays old state, so it must not make a terminal look recent.
        if !isRestoration, let sessionID = store.workspaces
            .first(where: { $0.id == workspaceID })?
            .tab(groupID: tabGroupID, tabID: tabID)?
            .terminalSession?.id {
            recordTerminalActivity([sessionID])
        }
        if report.agent == "antigravity" || report.agent == "grok" {
            let previous = nativeAgentLastActivityReports.updateValue(report, forKey: tabID)
            if previous?.agent == report.agent, previous?.sessionID == report.sessionID,
               previous?.activity == report.activity, previous?.turnID == report.turnID { return }
        }
        if report.agent == "codex", let tool = report.toolRequestID {
            switch report.activity {
            case .awaitingInput:
                pendingAgentToolRequests[tabID, default: [:]][tool, default: 0] += 1
            case .working:
                if let count = pendingAgentToolRequests[tabID]?[tool] {
                    pendingAgentToolRequests[tabID]?[tool] = count > 1 ? count - 1 : nil
                }
                // Completing a parallel tool doesn't answer another tool's permission request.
                if pendingAgentToolRequests[tabID]?.isEmpty == false { return }
            case .ready, .finished, .exited:
                pendingAgentToolRequests.removeValue(forKey: tabID)
            }
        } else {
            switch report.activity {
            case .ready, .working, .finished, .exited:
                pendingAgentToolRequests.removeValue(forKey: tabID)
            case .awaitingInput:
                break
            }
        }
        let isInFrontOfUser = isTabInFrontOfUser(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        )
        // Setting nil removes the entry, which is how a read tab loses its cook. A session that
        // only started, or has ended, has no cook to show and clears the tab the same way.
        let shown: AgentActivity? = report.activity.showsCook ? report.activity : nil
        if isRestoration {
            // The helper remembers process state, not which user already read its last turn.
            // Reconstruct questions/working state without manufacturing a fresh inbox event.
            agentAttention[tabID] = report.activity == .finished
                ? (agentInbox.activity(forTab: tabID) == .finished ? .finished : nil)
                : (isInFrontOfUser ? shown.flatMap(\.afterReading) : shown)
            companionHost.workspaceDidChange()
            return
        }
        agentAttention[tabID] = isInFrontOfUser ? shown.flatMap(\.afterReading) : shown
        agentLastChangeDates[tabID] = Date()
        if let sessionID = store.workspaces
            .first(where: { $0.id == workspaceID })?
            .tab(groupID: tabGroupID, tabID: tabID)?
            .terminalSession?.id {
            companionHost.publishAgentActivity(
                report,
                workspaceID: workspaceID,
                groupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
        // The bell keeps the same answer as the cook: a tab in front of the user has nothing to file.
        agentInbox.record(
            report.activity,
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            isTabVisible: isInFrontOfUser
        )
        companionHost.workspaceDidChange()
        // A banner is for being away from the app. With MyTerm in front, the cook has already said it.
        guard !isApplicationActive() else { return }
        postAgentNotification(for: report, workspaceID: workspaceID, tabID: tabID)
    }

    /// Called when the user reaches a tab, switches workspace, leaves a pane's full screen, or
    /// comes back to the app.
    func markVisibleTabsAsRead(in workspaceID: WorkspaceID) {
        guard !agentAttention.isEmpty,
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            return
        }
        for group in workspace.orderedGroups where isPaneOnScreen(group.id, in: workspaceID) {
            markAsRead(tabID: group.selectedTabID)
        }
    }

    func markVisibleTabsAsRead() {
        markVisibleTabsAsRead(in: store.selectedWorkspaceID)
    }

    func markAsRead(tabID: TabID) {
        let didRead = agentInbox.markRead(tabID: tabID)
        let activity = agentAttention[tabID]
        agentAttention[tabID] = activity?.afterReading
        if didRead || activity != agentAttention[tabID] {
            companionHost.workspaceDidChange()
        }
    }

    func forgetAgentAttention(forTab tabID: TabID) {
        pendingAgentToolRequests.removeValue(forKey: tabID)
        agentInbox.markRead(tabID: tabID)
        agentAttention.removeValue(forKey: tabID)
        agentStatusLines.removeValue(forKey: tabID)
        agentLastReportedActivity.removeValue(forKey: tabID)
        agentLastChangeDates.removeValue(forKey: tabID)
    }

    /// The inbox button and its shortcut. With the sidebar setting on, the sidebar switches between
    /// the workspace list and the inbox; otherwise the inbox opens as a sheet.
    func showSessionInbox(
        inSidebar: Bool = UserDefaults.standard.bool(forKey: SessionInboxSection.sidebarSettingKey)
    ) {
        guard inSidebar else {
            isSessionInboxPresented = true
            return
        }
        isSidebarInboxShown.toggle()
        if isSidebarInboxShown { isSidebarVisible = true }
    }

    /// Brings a tab forward, for a banner the user clicked.
    func revealTab(_ tabID: TabID, in workspaceID: WorkspaceID) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let group = workspace.orderedGroups.first(where: { $0.tabs.contains(where: { $0.id == tabID }) }) else {
            return
        }
        if store.selectedWorkspaceID != workspaceID {
            selectWorkspace(workspaceID)
        }
        selectTab(tabID, in: group.id)
    }

    private func postAgentNotification(
        for report: AgentActivityReport,
        workspaceID: WorkspaceID,
        tabID: TabID
    ) {
        guard agentNotifications.isEnabled,
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.allTabs.first(where: { $0.id == tabID }),
              let notification = AgentNotificationBuilder.notification(
                  for: report,
                  workspaceID: workspaceID,
                  workspaceTitle: workspace.displayTitle,
                  tabID: tabID,
                  tabTitle: tab.customTitle ?? tab.automaticDisplayTitle,
                  color: notificationColor(for: workspace),
                  naming: agentNotifications.naming
              ) else {
            return
        }
        agentNotificationPoster.post(notification)
    }

    /// The folder's colour identifies a group of workspaces, so it wins. A workspace outside a
    /// folder falls back to its own.
    private func notificationColor(for workspace: Workspace) -> WorkspaceColor? {
        if let folderID = workspace.folderID,
           let folder = store.folders.first(where: { $0.id == folderID }) {
            return folder.color
        }
        return workspace.color
    }

    /// In front of the user means the app is active, the workspace is selected, the pane is on
    /// screen, and so is the tab. A finished turn behind another window is still news, even in the
    /// selected tab.
    func isTabInFrontOfUser(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID
    ) -> Bool {
        guard isApplicationActive(),
              workspaceID == store.selectedWorkspaceID,
              isPaneOnScreen(tabGroupID, in: workspaceID),
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let group = workspace.orderedGroups.first(where: { $0.id == tabGroupID }) else {
            return false
        }
        return group.selectedTabID == tabID
    }

    /// A pane full screen is the only pane drawn; the others are as hidden as another workspace.
    private func isPaneOnScreen(_ tabGroupID: TabGroupID, in workspaceID: WorkspaceID) -> Bool {
        guard workspaceID == store.selectedWorkspaceID, let maximizedTabGroupID else { return true }
        return maximizedTabGroupID == tabGroupID
    }
}
