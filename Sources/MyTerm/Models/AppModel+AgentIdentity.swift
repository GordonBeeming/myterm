import MyTermCore

extension AppModel {
    func agentIdentity(forTab tabID: TabID) -> AgentIdentity? {
        _ = stateVersion
        return liveAgentTabs[tabID].flatMap(AgentIdentity.init(agentName:)) ?? foregroundAgentTabs[tabID]
    }

    func agentIdentity(forWorkspace workspaceID: WorkspaceID) -> AgentIdentity? {
        workspaceStatusTerminal(for: workspaceID).flatMap { agentIdentity(forTab: $0) }
    }

    func workspaceStatusTerminal(for workspaceID: WorkspaceID) -> TabID? {
        _ = stateVersion
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else { return nil }
        if let tab = workspace.selectedTab, tab.terminalSession != nil { return tab.id }

        let tabs = workspace.allTabs
        if let remembered = lastFocusedTerminalTabs[workspaceID],
           tabs.contains(where: { $0.id == remembered && $0.terminalSession != nil }) {
            return remembered
        }
        return tabs.first(where: { $0.terminalSession != nil })?.id
    }

    func showsIdleAgentIcon(forWorkspace workspaceID: WorkspaceID) -> Bool {
        resolvedSettings(for: .workspace(workspaceID))?.showsIdleAgentIcon ?? false
    }
}
