import Foundation
import MyTermCore
import MyTermRemote

/// The account's workspaces as the workspace screens draw them: the shared structure, with each
/// tab's live title and agent activity taken from the server it runs on.
enum AccountProjection {
    static func build(_ layout: AccountLayout, sessions: [String: [AccountSession]],
                      conversations: [String: [String: ConversationSummary]] = [:]) -> RemoteWorkspaceProjection {
        var live: [String: [UUID: AccountSession]] = [:]
        for (server, values) in sessions {
            live[server] = Dictionary(values.map { ($0.id.accountUUID, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let folderIDs = Set(layout.folders.map(\.id))
        return RemoteWorkspaceProjection(
            folders: layout.orderedFolders.map { folder in
                RemoteFolderProjection(id: WorkspaceFolderID(rawValue: folder.id.accountUUID), title: folder.title,
                                       color: folder.color.flatMap(WorkspaceColor.init(rawValue:)) ?? .blue)
            },
            workspaces: layout.orderedWorkspaces.map { workspace in
                RemoteWorkspaceItem(
                    id: WorkspaceID(rawValue: workspace.id.accountUUID), title: workspace.title,
                    // A folder deleted elsewhere must not hide its workspaces.
                    folderID: workspace.folderID.flatMap {
                        folderIDs.contains($0) ? WorkspaceFolderID(rawValue: $0.accountUUID) : nil
                    },
                    isPinned: workspace.isPinned,
                    color: workspace.color.flatMap(WorkspaceColor.init(rawValue:)), emoji: workspace.emoji,
                    layout: pane(workspace.layout),
                    groups: workspace.groups.map { group in
                        RemoteTabGroupProjection(
                            id: TabGroupID(rawValue: group.id.accountUUID),
                            tabs: group.tabs.compactMap {
                                tab($0, live: live[$0.serverID] ?? [:], conversations: conversations[$0.serverID] ?? [:])
                            })
                    })
            },
            terminalSnippets: layout.snippets.map(snippet),
            offersConversations: !layout.servers.isEmpty)
    }

    static func pane(_ node: AccountLayout.Node) -> RemotePaneLayout {
        switch node {
        case .group(let id):
            .group(TabGroupID(rawValue: id.accountUUID))
        case .split(let id, let axis, let weights, let children):
            .split(id: SplitNodeID(rawValue: id.accountUUID),
                   orientation: axis == .horizontal ? .horizontal : .vertical,
                   children: children.map(pane), weights: weights)
        }
    }

    static func snippet(_ value: AccountLayout.Snippet) -> TerminalSnippet {
        TerminalSnippet(id: value.id.accountUUID, title: value.title, text: value.text,
                        kind: TerminalSnippet.Kind(rawValue: value.kind) ?? .prompt,
                        workspaceID: value.workspaceID?.accountUUID)
    }

    /// nil for a kind of tab added by a newer MyTerm, which stays in the layout untouched.
    static func tab(_ tab: AccountLayout.Tab, live: [UUID: AccountSession],
                    conversations: [String: ConversationSummary] = [:]) -> RemoteTabProjection? {
        let kind: RemoteTabKind
        switch tab.kind {
        case .terminal: kind = .terminal
        case .browser: kind = .browser
        case .conversation: kind = .conversation
        default: return nil
        }
        let session = tab.sessionID.flatMap { live[$0.accountUUID] }
        let directory = session?.directory ?? tab.directory
        let summary = tab.conversation.flatMap { conversations[$0.id] }
        let title = [tab.customTitle, session?.title, summary?.title, tab.title]
            .compactMap(\.self).first { !$0.isEmpty } ?? tab.title
        let activity: AgentActivity? = switch session?.agentState {
        case .working?: .working
        case .awaitingInput?: .awaitingInput
        case .finished?: .finished
        case .idle?: .ready
        case nil: summary?.state.agentActivity
        }
        let lastChange = session?.changedAt.map(date) ?? summary?.updatedDate
        return RemoteTabProjection(
            id: TabID(rawValue: tab.id.accountUUID), title: title, kind: kind,
            terminalSessionID: tab.sessionID.map { TerminalSessionID(rawValue: $0.accountUUID) },
            browserURL: tab.url.flatMap(URL.init(string:)),
            workingDirectory: directory.map { URL(fileURLWithPath: $0) },
            isRunning: session?.running,
            agentActivity: activity,
            // A screen that only redraws must not make something read look new.
            agentActivityDate: session?.agentSince.map(date) ?? lastChange,
            agentLastChangeDate: lastChange,
            browserProfileStoreID: tab.profileID?.accountUUID,
            conversation: tab.conversation.map {
                RemoteConversationProjection(conversationID: $0.id.isEmpty ? nil : $0.id,
                                             agent: ConversationAgent($0.agent), baseFolder: $0.baseFolder,
                                             folder: $0.folder)
            })
    }

    private static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }
}
