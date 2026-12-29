import MyTermCore

/// Everything a sidebar workspace row draws, resolved once by the sidebar.
///
/// A row that took the whole `Workspace` compared unequal whenever any pane inside it changed
/// (a new working directory, fresh output), and a row that read the model's agent state itself
/// re-ran on every store change. With the values here, and nothing read from the model inside the
/// row, a change to one pane's metadata re-runs the row that shows it and leaves the rest alone.
struct SidebarWorkspaceRowModel: Equatable {
    let id: WorkspaceID
    let emoji: String?
    let title: String
    let isPinned: Bool
    let color: WorkspaceColor?
    let folderID: WorkspaceFolderID?
    let isSelected: Bool
    let attention: AgentActivity?
    let claudeAccount: ClaudeAccount?
    let claudeAccountLabel: String?
    let hasTerminalNotice: Bool
    let agentIdentity: AgentIdentity?
    let showsIdleAgentIcon: Bool
    var conversationState: ConversationState?

    /// What the row's agent slot shows, whether a terminal or a conversation reported it.
    var slotActivity: AgentActivity? {
        AgentActivity.mostUrgent(of: [attention, conversationState?.agentActivity].compactMap { $0 })
    }

    var displayTitle: String {
        guard let emoji, !emoji.isEmpty else { return title }
        return "\(emoji) \(title)"
    }

    /// Reads the model's agent state, so the caller's observation tracking covers it.
    @MainActor
    init(workspace: Workspace, model: AppModel) {
        let account = model.showsClaudeAccountBadge(forWorkspace: workspace.id)
        self.init(
            id: workspace.id,
            emoji: workspace.emoji,
            title: workspace.title,
            isPinned: workspace.isPinned,
            color: workspace.color,
            folderID: workspace.folderID,
            isSelected: model.store.selectedWorkspaceID == workspace.id,
            attention: model.agentAttention(forWorkspace: workspace.id),
            claudeAccount: account,
            claudeAccountLabel: account.map { model.claudeAccountLabel(for: $0) },
            hasTerminalNotice: model.hasTerminalNotice(inWorkspace: workspace.id),
            agentIdentity: model.rowAgentIdentity(forWorkspace: workspace.id),
            showsIdleAgentIcon: model.showsIdleAgentIcon(forWorkspace: workspace.id),
            conversationState: model.conversationState(forWorkspace: workspace.id)
        )
    }

    init(
        id: WorkspaceID,
        emoji: String?,
        title: String,
        isPinned: Bool,
        color: WorkspaceColor?,
        folderID: WorkspaceFolderID?,
        isSelected: Bool,
        attention: AgentActivity?,
        claudeAccount: ClaudeAccount?,
        claudeAccountLabel: String?,
        hasTerminalNotice: Bool,
        agentIdentity: AgentIdentity?,
        showsIdleAgentIcon: Bool,
        conversationState: ConversationState? = nil
    ) {
        self.id = id
        self.emoji = emoji
        self.title = title
        self.isPinned = isPinned
        self.color = color
        self.folderID = folderID
        self.isSelected = isSelected
        self.attention = attention
        self.claudeAccount = claudeAccount
        self.claudeAccountLabel = claudeAccountLabel
        self.hasTerminalNotice = hasTerminalNotice
        self.agentIdentity = agentIdentity
        self.showsIdleAgentIcon = showsIdleAgentIcon
        self.conversationState = conversationState
    }
}

/// The part of a workspace a drag needs from a row other than its own: where it sits. A row that
/// is skipped while nothing about it changed would otherwise keep a stale view of the order.
struct SidebarDropSlot: Hashable {
    let id: WorkspaceID
    let folderID: WorkspaceFolderID?
    let isPinned: Bool

    /// One value for the whole order, so a row can tell whether any other row moved without
    /// holding or comparing the list.
    static func layoutKey(of workspaces: [Workspace]) -> Int {
        var hasher = Hasher()
        for workspace in workspaces {
            hasher.combine(SidebarDropSlot(id: workspace.id, folderID: workspace.folderID, isPinned: workspace.isPinned))
        }
        return hasher.finalize()
    }
}
