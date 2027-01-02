import Foundation
import MyTermCore
import MyTermRemote

/// Changes to the account's workspaces made from this window.
extension SceneModel {
    enum CloseOutcome: Equatable {
        case closed
        /// These are still running and would be stopped.
        case needsConfirmation([String])
    }

    nonisolated static let defaultAgent = "claude"

    private func requireAccount() throws -> AccountModel {
        guard let account else { throw AccountModelError.notConnected }
        return account
    }

    /// Starts a tab of `kind` on `serverID`. A terminal is launched there before its tab is added.
    /// With an edge, the tab gets a pane of its own on that side of the group.
    @discardableResult
    func createTab(_ kind: RemoteTabKind, in groupID: TabGroupID, of workspaceID: WorkspaceID,
                   on serverID: String, url: URL? = nil, splitting edge: PaneEdge? = nil) async throws -> TabID {
        let account = try requireAccount()
        let tabID = UUID()
        let newGroupID = UUID().uuidString
        let splitID = UUID().uuidString
        let directory = workingDirectory(in: groupID, of: workspaceID, on: serverID)
        let place: @Sendable (inout AccountLayout, AccountLayout.Tab) throws -> Void = { layout, tab in
            try layout.addTab(tab, workspaceID: workspaceID.rawValue, groupID: groupID.rawValue)
            guard let edge else { return }
            try layout.splitTab(tabID, beside: groupID.rawValue, edge: edge,
                                newGroupID: newGroupID, splitID: splitID)
        }
        switch kind {
        case .terminal:
            _ = try await account.launchTerminal(
                on: serverID, request: AccountLaunchRequest(directory: directory)
            ) { layout, session in
                try place(&layout, AccountLayout.Tab(id: tabID.uuidString, title: "Terminal", kind: .terminal,
                                                     serverID: serverID, sessionID: session.uuidString,
                                                     directory: directory))
            }
        case .browser:
            try await account.edit { layout in
                let profileID = layout.browserProfileIDForNewMobileTab(workspaceID: workspaceID.rawValue)
                try place(&layout, AccountLayout.Tab(id: tabID.uuidString, title: url?.host ?? "Browser",
                                                     kind: .browser, serverID: serverID, url: url?.absoluteString,
                                                     profileID: profileID))
            }
        case .conversation:
            // With no folder known yet, the conversation pane asks for one.
            let base = directory ?? ""
            try await account.edit { layout in
                try place(&layout, AccountLayout.Tab(
                    id: tabID.uuidString, title: "Conversation", kind: .conversation, serverID: serverID,
                    conversation: AccountLayout.Conversation(id: "", agent: Self.defaultAgent,
                                                             baseFolder: base, folder: base)))
            }
        }
        return TabID(rawValue: tabID)
    }

    /// Adds a tab showing a conversation the server already has.
    @discardableResult
    func openConversation(_ summary: ConversationSummary, on serverID: String, in groupID: TabGroupID,
                          of workspaceID: WorkspaceID) async throws -> TabID {
        let tabID = UUID()
        try await requireAccount().edit { layout in
            try layout.addTab(AccountLayout.Tab(
                id: tabID.uuidString, title: summary.title, kind: .conversation, serverID: serverID,
                conversation: AccountLayout.Conversation(id: summary.id, agent: summary.agent.value,
                                                         baseFolder: summary.baseFolder, folder: summary.folder)),
                workspaceID: workspaceID.rawValue, groupID: groupID.rawValue)
        }
        return TabID(rawValue: tabID)
    }

    /// The folder a new tab starts in: the one a neighbouring tab on the same server is in.
    func workingDirectory(in groupID: TabGroupID, of workspaceID: WorkspaceID, on serverID: String) -> String? {
        guard let workspace = projection?.workspaces.first(where: { $0.id == workspaceID }) else { return nil }
        let groups = workspace.groups.filter { $0.id == groupID } + workspace.groups.filter { $0.id != groupID }
        return groups.lazy.flatMap(\.tabs)
            .filter { self.account?.serverID(forTab: $0.id.rawValue) == serverID }
            // A conversation tab names its folder rather than reporting a working directory.
            .compactMap { tab in
                tab.workingDirectory?.path
                    ?? self.account?.layout?.tab(tab.id.rawValue)?.conversation.map(\.folder).flatMap { $0.isEmpty ? nil : $0 }
            }
            .first
    }

    /// A new workspace starts with a terminal on the chosen server. Without one, which is an
    /// account with no servers, it starts empty.
    @discardableResult
    func createWorkspace(folderID: WorkspaceFolderID? = nil, on serverID: String? = nil,
                         groupID: UUID = UUID()) async throws -> WorkspaceID {
        let account = try requireAccount()
        let id = UUID()
        let tabID = UUID()
        let add: @Sendable (inout AccountLayout) throws -> Void = { layout in
            try layout.addWorkspace(id: id.uuidString, groupID: groupID.uuidString, title: "Workspace",
                                    folderID: folderID?.rawValue)
        }
        guard let serverID else {
            try await account.edit(add)
            return WorkspaceID(rawValue: id)
        }
        _ = try await account.launchTerminal(on: serverID, request: AccountLaunchRequest()) { layout, session in
            try add(&layout)
            try layout.addTab(AccountLayout.Tab(id: tabID.uuidString, title: "Terminal", kind: .terminal,
                                                serverID: serverID, sessionID: session.uuidString),
                              workspaceID: id, groupID: groupID)
        }
        return WorkspaceID(rawValue: id)
    }

    func createFolder() async throws {
        try await requireAccount().edit {
            $0.addFolder(id: UUID().uuidString, title: "Folder", color: WorkspaceColor.blue.rawValue)
        }
    }

    /// The titles of `tabs` whose shell may still be running, or whose agent may still be working.
    private func unstoppedTitles(_ tabs: [AccountLayout.Tab]) -> [String] {
        guard let account else { return [] }
        return tabs.filter { tab in
            if let conversation = tab.conversation?.id, !conversation.isEmpty {
                return account.conversationServer(tab.serverID)?.session?.isRunning(conversation) ?? true
            }
            guard tab.kind == .terminal, let sessionID = tab.sessionID else { return false }
            return !account.hasStopped(sessionID: sessionID, on: tab.serverID)
        }.map { "\($0.customTitle ?? $0.title) on \(account.serverName($0.serverID))" }
    }

    func closeTab(_ tabID: TabID, confirmed: Bool) async throws -> CloseOutcome {
        let account = try requireAccount()
        guard let tab = account.layout?.tab(tabID.rawValue) else { throw AccountLayoutEditError.missing }
        let running = unstoppedTitles([tab])
        if !confirmed, !running.isEmpty { return .needsConfirmation(running) }
        account.willClose([tab])
        try await account.edit { try $0.removeTab(tabID.rawValue) }
        await account.finishClosing([tab])
        return .closed
    }

    func closeWorkspace(_ workspaceID: WorkspaceID, confirmed: Bool) async throws -> CloseOutcome {
        let account = try requireAccount()
        guard let workspace = account.layout?.workspaces.first(where: {
            $0.id.accountUUID == workspaceID.rawValue
        }) else { throw AccountLayoutEditError.missing }
        let tabs = workspace.groups.flatMap(\.tabs)
        let running = unstoppedTitles(tabs)
        if !confirmed, !running.isEmpty { return .needsConfirmation(running) }
        account.willClose(tabs)
        try await account.edit { try $0.removeWorkspace(workspaceID.rawValue) }
        await account.finishClosing(tabs)
        return .closed
    }

    func renameTab(_ tabID: TabID, to title: String) async throws {
        try await requireAccount().edit { try $0.updateTab(tabID.rawValue) { $0.customTitle = title } }
    }

    func updateSharedSnippet(_ snippet: TerminalSnippet?, deleting id: UUID? = nil) async throws {
        let account = try requireAccount()
        if let snippet {
            try await account.edit { $0.upsertSnippet(snippet) }
        } else if let id {
            try await account.edit { $0.removeSnippet(id) }
        }
    }

    // MARK: Browser

    func browserProfileStoreID(_ route: BrowserRoute) -> UUID? {
        projection?.workspaces
            .first { $0.id.rawValue == route.workspaceID }?
            .groups.first { $0.id.rawValue == route.groupID }?
            .tabs.first { $0.id.rawValue == route.tabID }?
            .browserProfileStoreID
    }

    /// A local proxy whose far end is the tab's server.
    func openBrowserProxy(_ route: BrowserRoute, owner: UUID) async throws -> RemoteBrowserProxyEndpoint {
        guard let client = account?.client(for: route.serverID) else { throw AccountModelError.unknownServer }
        let tunnel = AccountBrowserTunnel(server: client)
        browserTunnels[owner] = tunnel
        do { return try await tunnel.start() }
        catch {
            await closeBrowserProxy(owner: owner)
            throw error
        }
    }

    func closeBrowserProxy(owner: UUID) async {
        await browserTunnels.removeValue(forKey: owner)?.stop()
    }

    /// The address the account has for a browser tab now.
    func browserAddress(_ route: BrowserRoute) -> URL? {
        account?.layout?.tab(route.tabID)?.url.flatMap(URL.init(string:))
    }

    /// Keeps a typed address on the shared tab, so it reopens there on every device.
    func saveBrowserAddress(_ route: BrowserRoute, _ url: URL) async {
        do {
            try await requireAccount().edit { try $0.updateTab(route.tabID) { $0.url = url.absoluteString } }
        } catch { errorMessage = error.localizedDescription }
    }

    /// What a conversation points at that only its server has: a file, or a page served there.
    func openFromConversation(_ url: URL, route: ConversationRoute) async {
        if url.isFileURL {
            openServerFile(serverID: route.serverID, path: url.path)
            return
        }
        guard let workspaceID = route.workspaceID, let groupID = route.groupID else {
            errorMessage = "Open this conversation in a workspace to follow that link."
            return
        }
        await openPage(url, on: route.serverID, groupID: groupID, workspaceID: workspaceID)
    }

    /// An address printed in a terminal that only its server can reach, such as its own localhost.
    func openFromTerminal(_ url: URL, route: TerminalRoute) async {
        await openPage(url, on: route.serverID, groupID: route.groupID, workspaceID: route.workspaceID)
    }

    /// Opens `url` in a new browser tab beside the pane it came from, loaded through that pane's server.
    private func openPage(_ url: URL, on serverID: String, groupID: UUID, workspaceID: UUID) async {
        let workspace = WorkspaceID(rawValue: workspaceID)
        let group = TabGroupID(rawValue: groupID)
        do {
            let tabID = try await createTab(.browser, in: group, of: workspace, on: serverID, url: url)
            requestedTab = PaneSelection(groupID: group, tabID: tabID)
            guard !path.isEmpty, let tab = projection?.workspaces.first(where: { $0.id == workspace })?
                .groups.flatMap(\.tabs).first(where: { $0.id == tabID }),
                  let browser = browserRoute(for: tab, groupID: group, workspaceID: workspace) else { return }
            path.append(.browser(browser))
        } catch { errorMessage = error.localizedDescription }
    }

    // MARK: Files

    /// A file named in a terminal. A relative name is one from the folder the pane is in.
    func openFileFromTerminal(_ path: String, route: TerminalRoute) {
        if path.hasPrefix("/") {
            openServerFile(serverID: route.serverID, path: path)
            return
        }
        let folder = projection?.workspaces.flatMap(\.groups).flatMap(\.tabs)
            .first { $0.id.rawValue == route.tabID }?.workingDirectory?.path(percentEncoded: false)
        guard let folder, folder.hasPrefix("/"), !path.hasPrefix("~") else {
            errorMessage = "MyTerm doesn't know which folder \"\(path)\" is in."
            return
        }
        openServerFile(serverID: route.serverID,
                       path: URL(filePath: folder, directoryHint: .isDirectory)
                           .appending(path: path).standardizedFileURL.path(percentEncoded: false))
    }

    // MARK: Moving tabs

    /// Puts a tab at another place in its pane, or in another pane.
    func moveTab(_ tabID: TabID, toIndex index: Int) async {
        do {
            try await requireAccount().edit { try $0.reorderTab(tabID.rawValue, to: index) }
        } catch { errorMessage = error.localizedDescription }
    }

    func moveTab(_ tabID: TabID, toGroup groupID: TabGroupID) async {
        do {
            try await requireAccount().edit { try $0.moveTab(tabID.rawValue, toGroup: groupID.rawValue) }
        } catch { errorMessage = error.localizedDescription }
    }

    func openServerFile(serverID: String, path: String) {
        sheet = .serverFile(ServerFileRequest(serverID: serverID, path: path))
    }

    func fileClient(_ serverID: String) throws -> AccountServerClient {
        guard let client = account?.client(for: serverID) else { throw AccountModelError.unknownServer }
        return client
    }

    func fileContents(_ request: ServerFileRequest) throws -> AsyncThrowingStream<AccountFileChunk, Error> {
        try fileClient(request.serverID).fileContents(path: request.path)
    }
}
