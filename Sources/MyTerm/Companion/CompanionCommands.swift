import Foundation
import MyTermCore
import MyTermRemote

enum CompanionCommandError: Error, LocalizedError, Equatable {
    case invalidPayload
    case wrongTarget
    case unsupportedOperation
    case activeProcessRequiresDesktopConfirmation
    case browserCookieSharingDisabled
    case diagnosticsTooFrequent
    case conversationsUnavailable

    var code: String {
        switch self {
        case .invalidPayload: "invalid_payload"
        case .wrongTarget: "wrong_target"
        case .unsupportedOperation: "unsupported_operation"
        case .activeProcessRequiresDesktopConfirmation: "active_process"
        case .browserCookieSharingDisabled: RemoteBrowserCookieTransfer.sharingDisabledCode
        case .diagnosticsTooFrequent: "diagnostics_too_frequent"
        case .conversationsUnavailable: "unsupported_operation"
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidPayload: "The command payload is invalid."
        case .wrongTarget: "The command target does not belong to the requested workspace or pane."
        case .unsupportedOperation: "This version of MyTerm does not support that remote operation."
        case .activeProcessRequiresDesktopConfirmation:
            "An active foreground process requires confirmation on the Mac before it can be closed."
        case .browserCookieSharingDisabled:
            "This workspace does not share browser sign-ins with companion devices."
        case .diagnosticsTooFrequent:
            "These logs were already sent in the last 30 seconds. Wait a moment, then send again."
        case .conversationsUnavailable: "Conversations are turned off on this Mac."
        }
    }
}

@MainActor
extension AppModel {
    /// What a paired Companion is told about. The Mac's own lists build on the same shape and ask
    /// for conversations too, as does a Companion that can show them; an older one must not get them.
    func companionWorkspaceProjection(includingConversations: Bool = false,
                                      offersConversations: Bool? = nil) -> RemoteWorkspaceProjection {
        RemoteWorkspaceProjection(
            folders: store.folders.map {
                RemoteFolderProjection(id: $0.id, title: $0.title, color: $0.color)
            },
            workspaces: store.workspaces.map { workspace in
                let companion = CompanionWorkspaceView(workspace)
                return RemoteWorkspaceItem(
                    id: workspace.id,
                    title: workspace.title,
                    folderID: workspace.folderID,
                    isPinned: workspace.isPinned,
                    color: workspace.color,
                    emoji: workspace.emoji,
                    preferences: try? store.resolvedSettings(for: workspace.id),
                    layout: includingConversations
                        ? workspace.layout.remotePaneLayout : companion.layout?.remotePaneLayout,
                    focusedGroupID: includingConversations ? workspace.focusedTabGroupID : companion.focusedGroupID,
                    groups: (includingConversations ? workspace.orderedGroups : companion.groups).map { group in
                        RemoteTabGroupProjection(
                            id: group.id,
                            selectedTabID: group.selectedTabID,
                            tabs: group.tabs.map { tab in
                                let conversation = tab.conversationSession
                                let kind: RemoteTabKind = conversation != nil ? .conversation
                                    : tab.terminalSession == nil ? .browser : .terminal
                                return RemoteTabProjection(
                                    id: tab.id,
                                    title: tab.customTitle ?? tab.automaticDisplayTitle,
                                    kind: kind,
                                    terminalSessionID: tab.terminalSession?.id,
                                    browserURL: tab.browserSession?.url,
                                    workingDirectory: tab.terminalSession?.workingDirectory,
                                    isRunning: tab.terminalSession.flatMap { terminalSessions[$0.id]?.isRunning },
                                    agentActivity: conversation == nil ? agentAttention[tab.id]
                                        : conversationState(for: tab)?.agentActivity,
                                    agentActivityDate: agentInbox.history.first { $0.tabID == tab.id }?.date,
                                    agentStatusLine: agentStatusLines[tab.id],
                                    agentLastChangeDate: agentLastChangeDates[tab.id],
                                    browserProfileStoreID: tab.browserSession?.profile?.persistentStoreID,
                                    conversation: conversation.map {
                                        RemoteConversationProjection(
                                            conversationID: $0.conversationID, agent: $0.agent,
                                            baseFolder: $0.baseFolder, folder: $0.folder)
                                    }
                                )
                            }
                        )
                    }
                )
            },
            terminalSnippets: terminalSnippetStore.snippets,
            offersConversations: offersConversations
        )
    }
}

private extension WorkspaceLayout {
    var remotePaneLayout: RemotePaneLayout {
        switch self {
        case .group(let group):
            .group(group.id)
        case .split(let id, let orientation, let children, let weights):
            .split(
                id: id,
                orientation: orientation,
                children: children.map(\.remotePaneLayout),
                weights: WorkspaceLayout.normalizedWeights(weights, count: children.count)
            )
        }
    }
}
