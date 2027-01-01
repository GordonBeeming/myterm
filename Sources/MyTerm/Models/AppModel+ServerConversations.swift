import Foundation
import MyTermCore
import MyTermPlatform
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

    /// The conversation that closing `tab` ends: none for a tab that has not started one, or while
    /// another tab, not in `closing`, still shows it.
    private func conversationEnded(byClosing tab: Tab, among closing: [Tab]) -> String? {
        guard let id = tab.conversationSession?.conversationID else { return nil }
        let going = Set(closing.map(\.id))
        let isStillShown = store.workspaces.lazy.flatMap(\.allTabs)
            .contains { $0.conversationSession?.conversationID == id && !going.contains($0.id) }
        return isStillShown ? nil : id
    }

    /// Closing a conversation ends its agent, as closing a terminal ends its shell. The
    /// conversation itself is kept, and can be opened and written to again.
    func endConversation(ofClosed tab: Tab) {
        guard let id = conversationEnded(byClosing: tab, among: [tab]) else { return }
        // This Mac's own host was never connected to, so no conversation of it can be running.
        if otherServerID(tab.serverID) == nil, conversations.session == nil { return }
        let coordinator = conversationCoordinator(forServer: tab.serverID)
        let title = tab.customTitle ?? tab.automaticDisplayTitle
        Task { [weak self] in
            do {
                try await coordinator.end(id)
            } catch ConversationSessionError.server(.notFound, _) {
                // Nothing is left to stop.
            } catch {
                self?.present(TerminalSessionFailure(
                    message: "“\(title)” was closed, but its agent may still be running. \(error.localizedDescription)"))
            }
        }
    }

    /// The conversations closing `tabs` would cut off, and those it might.
    func conversationsStopped(byClosing tabs: [Tab]) -> (running: [String], unverified: [String]) {
        var running: [String] = [], unverified: [String] = []
        for tab in tabs {
            guard let id = conversationEnded(byClosing: tab, among: tabs) else { continue }
            let session = existingCoordinator(forServer: tab.serverID)?.session
            if session == nil, otherServerID(tab.serverID) == nil { continue }
            let title = tab.customTitle ?? tab.automaticDisplayTitle
            switch session?.isRunning(id) {
            case true?: running.append(title)
            case false?: break
            case nil: unverified.append(title)
            }
        }
        return (running, unverified)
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
