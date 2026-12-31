import Foundation

/// The banner for a conversation the server gave up resuming. It names the conversation rather
/// than a tab, because one that no tab shows can still need the person.
public struct ConversationNotification: Equatable, Sendable {
    public let title: String
    public let body: String
    public let conversationID: String
    /// nil when no tab shows the conversation.
    public let workspaceID: WorkspaceID?
    public let color: WorkspaceColor?

    /// The body carries no path, error text or message: it can show on a locked screen.
    public init(agent: String, conversationID: String, conversationTitle: String,
                workspaceTitle: String?, workspaceID: WorkspaceID?, tabTitle: String?,
                color: WorkspaceColor?, naming: AgentNotificationNaming) {
        self.conversationID = conversationID
        self.workspaceID = workspaceID
        self.color = color
        title = AgentNotificationBuilder.title(
            workspaceTitle: workspaceTitle ?? "", tabTitle: tabTitle ?? conversationTitle, naming: naming)
        body = "\(agent) stopped and could not be resumed."
    }
}
