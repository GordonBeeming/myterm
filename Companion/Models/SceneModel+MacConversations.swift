import Foundation
import MyTermCore
import MyTermRemote
import MyTermUI

/// A tab, or a pane, still to be told which conversation it shows.
struct PendingConversationBind: Equatable, Sendable {
    let conversationID: String
    var replacing: String?
    let workspaceID: UUID
    let groupID: UUID
    /// nil for a conversation opened from the list, which the Mac places.
    let tabID: UUID?
    /// What was on screen when the person asked. The screen only moves while it is still there.
    let askedFrom: UUID?
}

extension SceneModel {
    static func macServerID(_ connectionID: SavedConnectionID) -> String { "mac:\(connectionID.storageKey)" }

    /// The conversations a route belongs to, whether a server's or the paired Mac's.
    func conversations(for serverID: String) -> CompanionConversationServer? {
        if let macConversations, macConversations.serverID == serverID { return macConversations }
        if let conversationServer, conversationServer.serverID == serverID { return conversationServer }
        return nil
    }

    // MARK: Routes

    /// nil for a tab that is not a conversation, or while no Mac is selected.
    func conversationRoute(for tab: RemoteTabProjection, groupID: TabGroupID, workspaceID: WorkspaceID,
                           connectionID: SavedConnectionID? = nil) -> ConversationRoute? {
        guard tab.kind == .conversation, let conversation = tab.conversation,
              let connectionID = connectionID ?? selectedConnectionID else { return nil }
        // A conversation this device made is known here before the Mac lists it on the tab.
        let pending = pendingBinds.values.first { $0.tabID == tab.id.rawValue }?.conversationID
        return ConversationRoute(serverID: Self.macServerID(connectionID),
                                 conversationID: conversation.conversationID ?? pending,
                                 baseFolder: conversation.baseFolder, tabID: tab.id.rawValue,
                                 workspaceID: workspaceID.rawValue, groupID: groupID.rawValue,
                                 agent: conversation.agent, folder: conversation.folder)
    }

    func conversationRoute(tabID: TabID, connectionID: SavedConnectionID,
                           projection: RemoteWorkspaceProjection) -> ConversationRoute? {
        for workspace in projection.workspaces {
            for group in workspace.groups {
                if let tab = group.tabs.first(where: { $0.id == tabID }) {
                    return conversationRoute(for: tab, groupID: group.id, workspaceID: workspace.id,
                                             connectionID: connectionID)
                }
            }
        }
        return nil
    }

    private func conversationTabs(in projection: RemoteWorkspaceProjection) -> [ConversationRoute] {
        projection.workspaces.flatMap { workspace in
            workspace.groups.flatMap { group in
                group.tabs.compactMap { conversationRoute(for: $0, groupID: group.id, workspaceID: workspace.id) }
            }
        }
    }

    // MARK: The tunnel

    /// Takes in a list from the Mac: starts following its conversations when it can carry them,
    /// settles the binds it shows as done, and moves panes on from bindings that changed.
    func applyConversations(in projection: RemoteWorkspaceProjection) async {
        let listed = Set(projection.workspaces.flatMap { $0.groups.flatMap { $0.tabs.map(\.id) } })
        tabsAwaitingProjection.subtract(listed)
        // Only a Mac that can carry conversations says whether it offers them.
        let carries = projection.offersConversations != nil
            || projection.workspaces.contains { $0.groups.contains { $0.tabs.contains(where: \.isConversation) } }
        let startedOffering = projection.offersConversations == true && lastConversationOffer == false
        lastConversationOffer = projection.offersConversations
        if carries, macConversations == nil {
            await startMacConversations()
        } else if startedOffering, let macConversations, macConversations.listStatus != .live {
            // The Mac may have refused the tunnel until now, for long enough to stop asking.
            await macConversations.reconnect()
        }
        settlePendingBinds(in: projection)
        macConversations?.follow(tabs: conversationTabs(in: projection),
                                 awaiting: Set(pendingBinds.values.compactMap(\.tabID)))
        pushRequestedConversation(in: projection)
    }

    /// Pushes `openWhenListed` once a list has it.
    func pushRequestedConversation(in projection: RemoteWorkspaceProjection) {
        guard let tabID = openWhenListed, let connectionID = selectedConnectionID,
              let route = conversationRoute(tabID: tabID, connectionID: connectionID, projection: projection)
        else { return }
        openWhenListed = nil
        path = [.conversation(route)]
    }

    private func startMacConversations() async {
        guard let connectionID = selectedConnectionID else { return }
        let transport = HostConversationTransport()
        let server = CompanionConversationServer(serverID: Self.macServerID(connectionID),
                                                 name: macName(for: connectionID), drafts: conversationDrafts)
        macTransport = transport
        server.channel = transport
        adopt(server)
        await server.follow(transport)
        guard macConversations === server else { return }
        await attachMacConversationLink()
    }

    /// Makes `server` the paired Mac's, so its panes bind tabs through this scene.
    func adopt(_ server: CompanionConversationServer) {
        macConversations = server
        server.conversationCreated = { [weak self] route, summary, replacing in
            self?.bind(conversationID: summary.id, replacing: replacing, from: route)
        }
        server.openExisting = { [weak self] route, summary in
            self?.bind(conversationID: summary.id, replacing: nil, from: route)
        }
    }

    /// Hands the transport the live connection, if there is one that can carry conversations.
    func attachMacConversationLink() async {
        guard let transport = macTransport, let sender = await conversationSender() else { return }
        await transport.attach(sender)
    }

    func suspendMacConversationLink() async {
        await macTransport?.detach()
    }

    func receiveConversationTunnel(_ parameters: ConversationTunnelParameters, generation: UUID) async {
        guard isCurrentConnection(generation) else { return }
        await macTransport?.receive(parameters)
    }

    /// Forgets the Mac's conversations at once, for a change of host that cannot wait for them.
    func dropMacConversations() {
        guard let server = forgetMacConversations() else { return }
        Task { await server.close() }
    }

    func closeMacConversations() async {
        await forgetMacConversations()?.close()
    }

    private func forgetMacConversations() -> CompanionConversationServer? {
        for task in bindTasks.values { task.cancel() }
        bindTasks = [:]
        pendingBinds = [:]
        tabsAwaitingProjection = []
        requestedTab = nil
        openWhenListed = nil
        lastConversationOffer = nil
        guard let server = macConversations else { return nil }
        macConversations = nil
        macTransport = nil
        path.removeAll {
            if case .conversation(let route) = $0 { route.serverID == server.serverID } else { false }
        }
        return server
    }

    // MARK: Binding

    /// The person started or picked a conversation in a tab.
    func bind(conversationID: String, replacing: String?, from route: ConversationRoute) {
        guard let tabID = route.tabID, let workspaceID = route.workspaceID, let groupID = route.groupID else {
            return
        }
        // A newer choice for the same tab replaces an unsettled one.
        for (key, bind) in pendingBinds where bind.tabID == tabID {
            bindTasks.removeValue(forKey: key)?.cancel()
            pendingBinds[key] = nil
        }
        start(PendingConversationBind(conversationID: conversationID, replacing: replacing,
                                      workspaceID: workspaceID, groupID: groupID, tabID: tabID,
                                      askedFrom: tabID))
    }

    /// The person picked a conversation from a pane's list, with no tab of its own yet.
    func openConversation(_ conversationID: String, in groupID: TabGroupID, of workspaceID: WorkspaceID) {
        start(PendingConversationBind(conversationID: conversationID, replacing: nil,
                                      workspaceID: workspaceID.rawValue, groupID: groupID.rawValue,
                                      tabID: nil, askedFrom: onScreenTab))
    }

    private func start(_ bind: PendingConversationBind) {
        pendingBinds[bind.conversationID] = bind
        run(bind.conversationID)
    }

    /// Resends what a lost connection left unanswered.
    func resumePendingBinds() {
        for key in pendingBinds.keys { run(key) }
    }

    private func run(_ key: String) {
        bindTasks[key]?.cancel()
        let sleep = bindRetrySleep
        bindTasks[key] = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self, await self.sendBind(key) else { return }
                attempt += 1
                do { try await sleep(ReconnectBackoff.delay(forAttempt: attempt)) } catch { return }
            }
        }
    }

    /// The Mac's answers that no resend can change.
    private static let permanentAttachFailures: Set<String> = [
        "wrong_target", "unsupported_operation", "invalid_payload", "host_update_required",
    ]

    /// True when the bind is still wanted and worth sending again.
    private func sendBind(_ key: String) async -> Bool {
        // Offline, it waits for the reconnect to resend it.
        guard connectionPhase == .online, let bind = pendingBinds[key], let hostID = selectedHostID else {
            return false
        }
        do {
            let payload = try JSONEncoder().encode(RemoteConversationAttachPayload(
                conversationID: bind.conversationID, replacing: bind.replacing))
            let data = try await command(.conversationAttach, metadata: MessageMetadata(
                hostID: hostID, workspaceID: bind.workspaceID, groupID: bind.groupID, tabID: bind.tabID
            ), payload: payload)
            guard !Task.isCancelled, pendingBinds[key] == bind else { return false }
            guard let data else { throw RemoteError.invalidMessage }
            let result = try JSONDecoder().decode(RemoteConversationAttachResult.self, from: data)
            pendingBinds[key] = nil
            settle(bind, at: result)
            return false
        } catch let failure as RemoteCommandFailure
            where Self.permanentAttachFailures.contains(failure.code) {
            guard pendingBinds[key] == bind else { return false }
            pendingBinds[key] = nil
            errorMessage = failure.message
            return false
        } catch is CancellationError {
            return false
        } catch {
            await DiagnosticsLog.shared.record(category: "conversation", "attach failed",
                                               detail: error.localizedDescription)
            return pendingBinds[key] == bind
        }
    }

    /// A list can arrive without the reply, so a tab showing a pending conversation settles it.
    private func settlePendingBinds(in projection: RemoteWorkspaceProjection) {
        for (key, bind) in pendingBinds {
            for workspace in projection.workspaces {
                for group in workspace.groups {
                    guard pendingBinds[key] != nil, let tab = group.tabs.first(where: {
                        $0.conversation?.conversationID == bind.conversationID
                    }) else { continue }
                    pendingBinds[key] = nil
                    bindTasks.removeValue(forKey: key)?.cancel()
                    settle(bind, at: RemoteConversationAttachResult(
                        workspaceID: workspace.id, groupID: group.id, tabID: tab.id))
                }
            }
        }
    }

    /// Follows the tab the Mac names. The screen moves only while the tab that asked is still the one
    /// being looked at; otherwise just the originating tab's route and saved choice are updated.
    private func settle(_ bind: PendingConversationBind, at result: RemoteConversationAttachResult) {
        guard let connectionID = selectedConnectionID else { return }
        let looking = onScreenTab == bind.askedFrom
            && (selectedWorkspaceID == nil || selectedWorkspaceID == bind.workspaceID)
        let origin = bind.tabID
        let listed = projection.flatMap {
            conversationRoute(tabID: result.tabID, connectionID: connectionID, projection: $0)
        }
        var route = listed ?? ConversationRoute(
            serverID: Self.macServerID(connectionID), conversationID: bind.conversationID, baseFolder: "",
            tabID: result.tabID.rawValue, workspaceID: result.workspaceID.rawValue,
            groupID: result.groupID.rawValue)
        route = ConversationRoute(
            serverID: route.serverID, conversationID: bind.conversationID, baseFolder: route.baseFolder,
            tabID: route.tabID, workspaceID: route.workspaceID, groupID: route.groupID,
            agent: route.agent, folder: route.folder)
        if let origin, origin != result.tabID.rawValue {
            let previous = ConversationRoute(serverID: route.serverID, conversationID: nil, baseFolder: "",
                                             tabID: origin)
            macConversations?.move(from: previous, to: route)
        }
        let selection = PaneSelection(groupID: result.groupID, tabID: result.tabID)
        let isListed = projection?.workspaces.contains { workspace in
            workspace.groups.contains { $0.tabs.contains { $0.id == result.tabID } }
        } == true
        // The route pushed for the tab that asked follows the conversation, on screen or under others.
        if listed != nil {
            path = path.enumerated().map { index, entry in
                guard case .conversation(let existing) = entry, let tab = existing.tabID,
                      tab == result.tabID.rawValue || tab == origin,
                      looking || index < path.count - 1 || tab == result.tabID.rawValue else { return entry }
                return .conversation(route)
            }
        }
        if looking {
            if !isListed { tabsAwaitingProjection.insert(result.tabID) }
            selectPane(selection, for: result.workspaceID)
            let wasPushed = !path.isEmpty
            if let selectedWorkspaceID, selectedWorkspaceID != result.workspaceID.rawValue {
                navigateToWorkspace(result.workspaceID.rawValue)
            }
            if origin != result.tabID.rawValue {
                requestedTab = selection
                if wasPushed, path.last?.tabID != result.tabID.rawValue {
                    path = [.conversation(route)]
                }
            }
        } else if let origin, paneSelection(for: result.workspaceID)?.tabID?.rawValue == origin {
            if !isListed { tabsAwaitingProjection.insert(result.tabID) }
            selectPane(selection, for: result.workspaceID)
        }
    }

    /// Creating a tab leaves the Mac's selection alone. This device follows the new tab.
    func createTab(_ kind: RemoteTabKind, in groupID: TabGroupID, of workspaceID: WorkspaceID) async throws -> TabID {
        guard let hostID = selectedHostID else { throw RemoteError.disconnected }
        guard let result = try await command(.tabCreate, metadata: MessageMetadata(
            hostID: hostID, workspaceID: workspaceID.rawValue, groupID: groupID.rawValue
        ), payload: try JSONEncoder().encode(RemoteTabCreatePayload(kind: kind))) else {
            throw RemoteError.invalidMessage
        }
        let tabID = TabID(rawValue: try JSONDecoder().decode(RemoteIdentifierResult.self, from: result).id)
        let isListed = projection?.workspaces.contains { workspace in
            workspace.groups.contains { $0.tabs.contains { $0.id == tabID } }
        } == true
        if !isListed { tabsAwaitingProjection.insert(tabID) }
        return tabID
    }

    /// Why conversations are missing from a Mac's tabs, or why none can be started there.
    func conversationNotice(usesConversations: Bool) -> String? {
        guard selectedConnectionID != nil, let projection else { return nil }
        if projection.conversationsOmitted == true {
            return "Conversations are hidden because this Mac has too many tabs to describe."
        }
        guard usesConversations else { return nil }
        switch projection.offersConversations {
        case nil: return "Update MyTerm on this Mac to see its conversations here."
        case false?: return "Conversations are turned off on this Mac. Turn them on in its settings to start one."
        case true?: return nil
        }
    }
}
