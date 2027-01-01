import Foundation
import MyTermCore
import MyTermUI

/// Which server a conversation is on, and the coordinator that talks to it.
extension AppModel {
    /// nil for this Mac's own server, however a tab happens to name it.
    func otherServerID(_ serverID: String?) -> String? {
        serverID == remotePanes.localServerID ? nil : serverID
    }

    func conversationCoordinator(forServer serverID: String?) -> ConversationCoordinator {
        guard let serverID = otherServerID(serverID) else { return conversations }
        return remoteConversations.coordinator(for: serverID) { [weak self] in
            guard let self else { return nil }
            do {
                return try remotePanes.server(serverID).conversations?()
            } catch {
                ConversationCoordinator.log("\(remotePanes.name(of: serverID)) is not reachable: \(error.localizedDescription)")
                return nil
            }
        }
    }

    /// nil for a server nothing has been asked of yet, so reading a tab's state connects nothing.
    func existingCoordinator(forServer serverID: String?) -> ConversationCoordinator? {
        guard let serverID = otherServerID(serverID) else { return conversations }
        _ = remoteConversations.generation
        return remoteConversations.coordinators[serverID]
    }

    func conversationServerID(ofPane paneID: PaneID) -> String? {
        otherServerID(store.workspaces.lazy.flatMap(\.allTabs)
            .first { $0.conversationSession?.paneID == paneID }?.serverID)
    }

    func conversationCoordinator(forPane paneID: PaneID) -> ConversationCoordinator {
        conversationCoordinator(forServer: conversationServerID(ofPane: paneID))
    }

    var allConversationCoordinators: [ConversationCoordinator] {
        _ = remoteConversations.generation
        return [conversations] + remoteConversations.coordinators.values
    }

    func releaseConversationPane(_ paneID: PaneID) {
        // Every one of them, because the tab may already be gone and with it the server's name.
        for coordinator in allConversationCoordinators { coordinator.release(paneID) }
        if serverFolderPicks.request?.paneID == paneID { serverFolderPicks.finish(nil) }
    }

    /// Whether a conversation tab's server can be talked to at all right now.
    func isConversationServerKnown(_ serverID: String?) -> Bool {
        guard let serverID = otherServerID(serverID) else { return true }
        return remotePanes.servers.contains { $0.id == serverID }
    }

    /// Where an image of a conversation on another server is kept while this Mac shows it.
    func conversationImageFiles(forServer serverID: String?) -> ConversationImageFiles? {
        guard let serverID = otherServerID(serverID) else { return conversationImageFiles }
        do {
            guard let client = try remotePanes.server(serverID).client else { return nil }
            return .on(client, cache: terminalContinuityDirectory
                .appending(path: "server-conversations", directoryHint: .isDirectory)
                .appending(path: RemoteConversations.folderName(serverID), directoryHint: .isDirectory)
                .appending(path: "images", directoryHint: .isDirectory))
        } catch {
            ConversationCoordinator.log("Images are unavailable for \(remotePanes.name(of: serverID)): \(error.localizedDescription)")
            return nil
        }
    }

    /// Sets a server's folder on a conversation tab that was opened before one was known.
    func chooseConversationFolder(_ folder: String, paneID: PaneID) {
        for workspace in store.workspaces {
            for group in workspace.orderedGroups {
                guard let tab = group.tabs.first(where: { $0.conversationSession?.paneID == paneID }) else { continue }
                perform {
                    try store.updateConversationSession(
                        workspaceID: workspace.id, tabGroupID: group.id, tabID: tab.id
                    ) {
                        $0.baseFolder = folder
                        $0.folder = folder
                    }
                }
                return
            }
        }
    }
}
