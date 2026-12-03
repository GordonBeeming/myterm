import Foundation
import MyTermCore

/// Which Claude account a tab's Claude Code is signed in as.
///
/// The hook reports whether `CLAUDE_CONFIG_DIR` is set and to what, which decides the account.
/// Reports arrive with every tool call, so a profile is read again only when its file changes,
/// which is also how a `/login` to someone else shows up.
extension AppModel {
    func claudeAccount(forTab tabID: TabID) -> ClaudeAccount? {
        guard agentIdentity(forTab: tabID) == .claude else { return nil }
        return claudeAccountTabs[tabID]
    }

    func updateForegroundClaudeAccount(_ configuration: ClaudeConfiguration?, forTab tabID: TabID) {
        guard liveAgentTabs[tabID] != AgentIdentity.claude.rawValue else { return }
        setIfChanged(\.claudeAccountTabs, forTab: tabID, to: configuration.map(claudeAccount))
    }

    func claudeAccount(forWorkspace workspaceID: WorkspaceID) -> ClaudeAccount? {
        guard let tabID = workspaceStatusTerminal(for: workspaceID) else { return nil }
        return claudeAccount(forTab: tabID)
    }

    /// The badge is for the account that is not the usual one, unless the usual one is asked for
    /// too. Every Claude tab still names its account when hovered.
    func showsClaudeAccountBadge(forWorkspace workspaceID: WorkspaceID) -> ClaudeAccount? {
        _ = stateVersion
        let settings = store.globalSettings
        guard settings.showsClaudeAccount,
              let account = claudeAccount(forWorkspace: workspaceID),
              !account.isDefault || settings.showsDefaultClaudeAccount else { return nil }
        return account
    }

    /// What the badge, and anything read aloud for it, calls an account.
    func claudeAccountLabel(for account: ClaudeAccount) -> String {
        account.label(store.globalSettings.claudeAccountLabel)
    }

    func recordClaudeAccount(_ report: AgentActivityReport, tabID: TabID) {
        guard report.agent == AgentIdentity.claude.rawValue else { return }
        guard let configuration = report.claudeConfiguration else {
            // A report that cannot name its account keeps the one on record only while it is known
            // to come from the same conversation. A new conversation may run as someone else, and a
            // report without a session ID cannot show it is not one.
            let isSameConversation = report.sessionID != nil && report.sessionID == claudeAccountSessionIDs[tabID]
            if report.activity == .ready || !isSameConversation {
                forgetClaudeAccount(forTab: tabID)
            }
            return
        }
        claudeAccountSessionIDs[tabID] = report.sessionID
        let account = claudeAccount(configuration)
        setIfChanged(\.claudeAccountTabs, forTab: tabID, to: account)
    }

    /// The profile a hook reported for this conversation before, as the pane saved it.
    func savedClaudeConfiguration(
        for report: AgentActivityReport,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID
    ) -> ClaudeConfiguration? {
        guard let sessionID = report.sessionID,
              let saved = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
                  .terminalSession?.agentSession,
              saved.agent == report.agent, saved.sessionID == sessionID else { return nil }
        return saved.claudeConfiguration
    }

    func forgetClaudeAccount(forTab tabID: TabID) {
        setIfChanged(\.claudeAccountTabs, forTab: tabID, to: nil)
        claudeAccountSessionIDs.removeValue(forKey: tabID)
    }

    private func claudeAccount(_ configuration: ClaudeConfiguration) -> ClaudeAccount {
        let profile = ClaudeAccount.profileURL(for: configuration, home: claudeAccountHome)
        let modified = (try? FileManager.default.attributesOfItem(atPath: profile.path))?[.modificationDate] as? Date
        if let cached = claudeAccountProfiles[profile.path], cached.modified == modified {
            return cached.account
        }
        let account = ClaudeAccount.read(configuration, home: claudeAccountHome)
        claudeAccountProfiles[profile.path] = (modified, account)
        return account
    }
}
