import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import MyTermBrowserSync
import os

extension AppModel {
    /// Starts keeping the workspaces the same as the account's copy. Asking again for the same
    /// account and server leaves the running sync alone.
    func startAccountWorkspaces(account: CloudflareRelayAccount, endpointKey: CloudflareRelayEndpointKey,
                                relay: CloudflareRelayClient, server: AccountServerIdentity,
                                connectionState: @escaping @MainActor (AccountRelayConnection.State) -> Void = { _ in }
    ) throws {
        guard let directory = serverAccount?.accountDirectory else { return }
        let key = [account.id.uuidString, account.anchor, server.id, endpointKey.endpointID].joined(separator: "|")
        guard key != accountWorkspacesKey else { return }
        accountWorkspaces?.stop()
        browserSignIns?.stop()
        for lease in browserSignInLeases.values { lease.close() }
        browserSignInLeases.removeAll()
        browserSignIns = BrowserSignIns(anchor: account.anchor, accountID: account.id,
                                        clientID: endpointKey.endpointID, relay: relay.relay)

        // Beside the account folder, which belongs to the server.
        let namespace = directory.deletingLastPathComponent()
        let keys = AccountLayoutKeyFile(url: directory.appendingPathComponent("layout-key.json"))
        let layouts = AccountLayoutStore(
            account: account, endpointKey: endpointKey, relay: relay,
            key: { try keys.current() },
            cache: namespace.appendingPathComponent("account-layout-cache.json"),
            keyForGeneration: { try keys.key(generation: $0) })
        let sync = AccountWorkspaceSync(
            store: store, layouts: layouts, account: account.id.uuidString.lowercased() + "|" + account.anchor,
            server: server, clientEndpointID: endpointKey.endpointID,
            browserPolicy: { [weak self] workspace in
                guard let self, let settings = try? self.store.resolvedSettings(for: workspace.id) else {
                    return .init(allowed: false, profileID: workspace.id.rawValue.uuidString)
                }
                let profile = self.browserDataProfileResolver.resolve(scope: settings.browserDataScope, workspace: workspace)
                return .init(allowed: settings.sharesBrowserSignInsWithCompanion,
                             profileID: profile.persistentStoreID.uuidString)
            }, stateFile: namespace.appendingPathComponent("account-workspaces.json"),
            sessionID: { [weak self] in self?.serverSessionID(for: $0) },
            apply: { [weak self] in try self?.applyAccountWorkspaces($0) },
            snippets: terminalSnippetStore, removals: accountDeletionLog(in: namespace),
            isRunningShell: { [weak self] in
                guard let session = self?.terminalSessions[$0], !(session is RemoteTerminalSession) else { return false }
                return session.isRunning
            })
        accountWorkspaces = sync
        accountWorkspacesKey = key
        let connection = AccountRelayConnection(account: account, endpointKey: endpointKey, relay: relay)
        remotePanes.copyTabsFile = namespace.appendingPathComponent("account-copy-tabs.json")
        remotePanes.namesFile = namespace.appendingPathComponent("account-server-names.json")
        remotePanes.connect(localServerID: server.id) { target in
            let client = try AccountServerClient(connection: connection, server: target, endpointKey: endpointKey)
            return .init(channel: { client.terminal(session: $0) }, clientID: client.clientID,
                         launch: { try await client.launch($0) }, stop: { try await client.stop(session: $0) }, client: client,
                         sessions: { try await client.sessions() },
                         conversations: { RemoteConversationLink(client.conversations()) })
        } closing: {
            await connection.close()
        }
        remoteConversations.closeAll()
        remoteConversations.onCreate = { [weak self] serverID, coordinator in
            self?.observeConversationSummaries(of: coordinator, serverID: serverID)
        }
        sync.onLayout = { [weak self] layout in
            self?.accountBrowserLayout = layout
            self?.remotePanes.update(servers: layout.servers, removedNames: RemotePanes.removedNames(in: layout))
            self?.followRemoteConversations()
            self?.attachBrowserSignInsToOpenBrowsers()
        }
        sync.onSent = { [weak self] revision in
            // This Mac's server passes it on, so other devices need not wait for their next look.
            Task { [weak self] in
                do {
                    try await self?.remotePanes.server(server.id).client?.layoutChanged(revision: revision)
                } catch {
                    Logger(subsystem: "com.gordonbeeming.myterm", category: "account-workspaces")
                        .notice("This Mac's server was not told of a change: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        accountConnectionWatch?.cancel()
        accountConnectionWatch = Task {
            for await state in await connection.states {
                // A connection that has been replaced has nothing more to say.
                guard !Task.isCancelled else { return }
                connectionState(state)
            }
        }
        Task { await connection.setActive(true) }
        followAccountChanges()
        sync.start()
    }

    /// Leaves the account's copy alone from now on. The workspaces stay here, and a later start works.
    func stopAccountWorkspaces() {
        browserSignIns?.stop()
        browserSignIns = nil
        accountBrowserLayout = nil
        for lease in browserSignInLeases.values { lease.close() }
        browserSignInLeases.removeAll()
        accountWorkspaces?.stop()
        accountWorkspaces = nil
        accountWorkspacesKey = nil
        accountConnectionWatch?.cancel()
        accountConnectionWatch = nil
        remoteConversations.closeAll()
        remotePanes.disconnect()
    }

    /// Writes down what is removed from the first moment of a launch, for a Mac that is in an
    /// account, whether or not its first sync has finished. The sync itself starts later, once
    /// the server has answered.
    func recordAccountDeletions() {
        guard let directory = serverAccount?.accountDirectory else { return }
        let namespace = directory.deletingLastPathComponent()
        let joined = [directory.appendingPathComponent("layout-key.json"),
                      namespace.appendingPathComponent("account-workspaces.json")]
        guard joined.contains(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return }
        _ = accountDeletionLog(in: namespace)
        followAccountChanges()
    }

    private func accountDeletionLog(in namespace: URL) -> AccountDeletionLog {
        if let accountRemovals { return accountRemovals }
        let log = AccountDeletionLog(file: namespace.appendingPathComponent("account-deletions.json")) { [store, weak self] in
            AccountDeletionLog.items(of: store.snapshot, snippets: self?.terminalSnippetStore.snippets ?? [])
        }
        accountRemovals = log
        return log
    }

    private func followAccountChanges() {
        // Both stores are only used from the main actor.
        let changed: () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                self?.accountRemovals?.contentChanged()
                self?.accountWorkspaces?.storeChanged()
            }
        }
        store.onChange = changed
        terminalSnippetStore.onChange = changed
    }

    func applyAccountWorkspaces(_ result: AccountWorkspaceImport.Result) throws {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        // Before any pane starts, so it attaches to the session instead of launching another.
        if let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine {
            for (terminal, session) in result.adoptions {
                try engine.adoptServerSession(paneID: terminal.rawValue, sessionID: session)
            }
        }
        #endif
        let before = store.viewRevision
        // Publishes the change to the views when there is one.
        try performCompanionMutation {
            try store.replaceFromAccount(folders: result.folders, workspaces: result.workspaces)
        }
        guard store.viewRevision != before else { return }
        for tab in result.removed { releaseRuntimeObjects(in: tab) }
        // A conversation another device started on this Mac's server has to be followed here too,
        // or closing its tab could neither warn about it nor end it.
        if conversations.session == nil, store.workspaces.lazy.flatMap(\.allTabs).contains(where: {
            $0.conversationSession?.conversationID != nil && self.otherServerID($0.serverID) == nil
        }) {
            startConversationsIfNeeded()
        }
        restoreRuntimeObjects(in: store.selectedWorkspace)
    }

    /// Closing a tab of another server ends its shell there, as closing one of this Mac's does.
    func closeRemoteTab(_ tab: Tab) {
        remotePanes.release(tab.id)
        if let conversation = tab.conversationSession {
            endConversation(ofClosed: tab)
            releaseConversationPane(conversation.paneID)
        }
        guard tab.terminalSession != nil, let serverID = tab.serverID,
              let session = tab.serverSessionID.flatMap({ UUID(uuidString: $0) }) else { return }
        Task { [weak self] in
            do {
                try await self?.remotePanes.stop(session: session, on: serverID)
            } catch {
                self?.present(error)
            }
        }
    }

    /// Reopening a closed tab starts a shell again where it was, and rejoins its agent, as it does
    /// for a tab of this Mac. The server holds no output for a shell that was stopped, so the new
    /// one is given what this Mac kept.
    func restartRemoteTerminal(_ pane: RemoteTerminalSession, tab: Tab, terminal: TerminalSession,
                               serverID: String, command: String?,
                               workspaceID: WorkspaceID, tabGroupID: TabGroupID) {
        pane.onNeedsLink = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                var command = command
                let directory = terminal.workingDirectory?.path
                let started: UUID
                do {
                    started = try await remotePanes.launch(on: serverID, directory: directory,
                                                           history: terminal.recentText)
                } catch AccountError.refused where directory != nil {
                    // The folder may have gone. A conversation belongs to it, so neither is kept.
                    command = nil
                    started = try await remotePanes.launch(on: serverID, directory: nil,
                                                           history: terminal.recentText)
                }
                // Found again by now: the pane may have been moved while its shell started.
                guard terminalSessions[terminal.id] === pane, let location = location(of: tab.id) else {
                    // Closed again while it started; a shell nothing shows would run for ever.
                    try await remotePanes.stop(session: started, on: serverID)
                    return
                }
                try store.updateServerSession(workspaceID: location.workspaceID, tabGroupID: location.tabGroupID,
                                              tabID: tab.id, serverSessionID: started.uuidString)
                pane.firstCommand = command
                remotePanes.add(pane, tabID: tab.id, serverID: serverID, session: started)
            } catch {
                guard terminalSessions[terminal.id] === pane else { return }
                // Looking at the pane again asks again.
                pane.onNeedsLink = { [weak self, weak pane] in
                    guard let self, let pane else { return }
                    restartRemoteTerminal(pane, tab: tab, terminal: terminal, serverID: serverID,
                                          command: command, workspaceID: workspaceID, tabGroupID: tabGroupID)
                }
                pane.connectionFailed(error.localizedDescription)
                present(error)
            }
        }
    }

    private func location(of tabID: TabID) -> (workspaceID: WorkspaceID, tabGroupID: TabGroupID)? {
        for workspace in store.workspaces {
            if let groupID = workspace.groupID(containing: tabID) { return (workspace.id, groupID) }
        }
        return nil
    }

    private func serverSessionID(for terminal: TerminalSessionID) -> UUID? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return nil }
        do {
            return try engine.serverSessionID(paneID: terminal.rawValue)
        } catch {
            // Sent on a later pass, once the pane's record can be read.
            Logger(subsystem: "com.gordonbeeming.myterm", category: "account-workspaces")
                .error("A pane's session could not be read: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        #else
        return nil
        #endif
    }
}

/// The layout key the server of this Mac keeps, with the ones it replaced.
struct AccountLayoutKeyFile: Sendable {
    let url: URL

    private struct Held: Decodable { let previous: [AccountLayoutKey]? }

    private func read() throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func current() throws -> AccountLayoutKey? {
        try read().map { try JSONDecoder().decode(AccountLayoutKey.self, from: $0) }
    }

    func key(generation: UInt32) throws -> AccountLayoutKey? {
        guard let data = try read() else { return nil }
        let current = try JSONDecoder().decode(AccountLayoutKey.self, from: data)
        if current.generation == generation { return current }
        return try JSONDecoder().decode(Held.self, from: data).previous?.first { $0.generation == generation }
    }
}
