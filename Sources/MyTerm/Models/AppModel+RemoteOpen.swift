import Foundation
import MyTermCore
import MyTermRemote

/// Links and paths clicked in a pane of another server, which mean that server's.
extension AppModel {
    func remoteClient(_ serverID: String) throws -> AccountServerClient {
        guard let client = try remotePanes.server(serverID).client else { throw RemoteError.offline }
        return client
    }

    /// Opens an address as `serverID` sees it, beside the pane it was clicked in.
    func openRemoteURL(
        _ url: URL, serverID: String, workspaceID: WorkspaceID, tabID: TabID, takesFocus: Bool = true
    ) {
        if url.isFileURL {
            openRemoteFile(url.path(percentEncoded: false), relativeTo: nil, serverID: serverID,
                           workspaceID: workspaceID, tabID: tabID)
            return
        }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            // ssh and the like name their own destination.
            open(url, in: workspaceID)
            return
        }
        Task { [weak self] in
            guard let self else { return }
            // Another browser cannot reach the server's own network.
            var isOnServer = false
            if let host = url.host(percentEncoded: false) {
                isOnServer = await RemoteLoopback.placement(of: host, resolve: remoteBrowsers.resolve) == .server
            }
            if !isOnServer, openInExternalBrowser(url, workspaceID: workspaceID, mayActivate: takesFocus) { return }
            openRemotePane(url, serverID: serverID, workspaceID: workspaceID, tabID: tabID, takesFocus: takesFocus)
        }
    }

    private func openRemotePane(
        _ url: URL, serverID: String, workspaceID: WorkspaceID, tabID: TabID, takesFocus: Bool
    ) {
        guard let tab = store.workspaces.first(where: { $0.id == workspaceID })?.tab(id: tabID),
              tab.serverID == serverID else {
            errorDescription = "The pane the link was in is closed."
            return
        }
        createBrowserPane(url: url, in: workspaceID, tabID: tabID, beside: tab.paneID, takesFocus: takesFocus)
    }

    /// Opens a path of `serverID` in the viewer a file of this Mac gets: a folder in a terminal,
    /// a page in a browser tab, and anything else in whatever opens such a file here.
    @discardableResult
    func openRemoteFile(
        _ path: String, relativeTo directory: String?, serverID: String,
        workspaceID: WorkspaceID, tabID: TabID
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self else { return }
            do {
                let full = try RemoteFiles.absolutePath(path, relativeTo: directory)
                let request = RemoteFiles.requestPath(full)
                let client = try remoteClient(serverID)
                do {
                    _ = try await client.readFile(path: request, offset: 0, length: 1)
                } catch AccountError.refused(RemoteFiles.folderRefusal) {
                    if let group = store.workspaces.first(where: { $0.id == workspaceID })?
                        .groupID(containing: tabID) {
                        open(.terminal, onOtherServer: serverID, at: .tab(workspaceID, group), directory: request)
                    }
                    return
                }
                try await showRemoteFile(full, client: client, serverID: serverID,
                                         workspaceID: workspaceID, tabID: tabID)
            } catch {
                present(error)
            }
        }
    }

    private func showRemoteFile(
        _ path: String, client: AccountServerClient, serverID: String,
        workspaceID: WorkspaceID, tabID: TabID
    ) async throws {
        var address = URLComponents()
        address.scheme = "file"
        address.host = ""
        address.path = path
        guard let url = address.url,
              let tab = store.workspaces.first(where: { $0.id == workspaceID })?.tab(id: tabID) else { return }
        if try store.resolvedSettings(for: workspaceID).matchesBrowserFile(url) {
            createBrowserPane(url: url, in: workspaceID, tabID: tabID, beside: tab.paneID)
            return
        }
        let copy = try await RemoteFiles.download(
            RemoteFiles.requestPath(path), serverID: serverID,
            read: { client.fileContents(path: $0) },
            into: RemoteFiles.cacheRoot)
        // Named by the server's side, so it is never run here. The copy is a file of this Mac, so no tab of
        // the server is given as its origin: a page its opener shows would be looked for over there.
        open(copy, in: workspaceID, isAgentNamed: true, copyOfServer: serverID)
    }
}
