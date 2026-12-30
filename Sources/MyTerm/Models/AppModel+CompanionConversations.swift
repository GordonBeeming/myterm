import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import MyTermUI

/// What a Companion was last told about one conversation tab.
struct CompanionConversationTab: Equatable {
    let tabID: TabID
    let pane: ConversationPaneSession
    let activity: AgentActivity?
}

/// Why a Companion's request to bind a tab to a conversation did not happen.
enum CompanionConversationAttachError: LocalizedError {
    case hostUnavailable

    var errorDescription: String? {
        "This Mac’s conversation host did not answer. Try again."
    }
}

@MainActor
extension AppModel {
    // MARK: - What a Companion is offered

    /// Whether this Mac can carry conversations at all, so existing ones can be opened.
    var companionConversationsAvailable: Bool {
        conversations.isAvailable
            && (store.globalSettings.usesConversations || conversations.memory.hasUsedConversations
                || store.workspaces.contains { $0.allTabs.contains(where: \.isConversation) })
    }

    var offersNewCompanionConversations: Bool {
        store.globalSettings.usesConversations && conversations.isAvailable
    }

    func makeCompanionConversationTransport() -> (any ConversationTransport)? {
        companionConversationsAvailable ? conversations.server?.makeTransport() : nil
    }

    /// The projection as it goes to a paired peer. A peer that can show conversations gets their
    /// tabs, unless they make the description too big to send; then it gets the older shape and is
    /// told why. `fits` answers whether an encoded projection fits one message.
    func companionProjectionModel(
        supportsConversations: Bool,
        fits: (Data) -> Bool
    ) throws -> (model: Data, includesConversations: Bool) {
        let encoder = JSONEncoder()
        guard supportsConversations else {
            return (try encoder.encode(companionWorkspaceProjection()), false)
        }
        let full = try encoder.encode(companionWorkspaceProjection(
            includingConversations: true, offersConversations: offersNewCompanionConversations))
        if fits(full) { return (full, true) }
        ConversationCoordinator.log("Conversation tabs left out of a Companion update that was too big.")
        let filtered = companionWorkspaceProjection()
        return (try encoder.encode(RemoteWorkspaceProjection(
            folders: filtered.folders, workspaces: filtered.workspaces,
            terminalSnippets: filtered.terminalSnippets,
            // A tab made now would be left out as well.
            offersConversations: false, conversationsOmitted: true)), false)
    }

    // MARK: - Attaching

    /// Binds a tab to a conversation the Companion created or picked, and says where it ended up.
    /// Every await happens before `isCurrent` is asked, so a request from a connection that has
    /// since gone changes nothing.
    func attachCompanionConversation(
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID?,
        payload: RemoteConversationAttachPayload,
        isCurrent: () -> Bool
    ) async throws -> RemoteConversationAttachResult {
        guard store.workspaces.contains(where: { $0.id == workspaceID }) else {
            throw CompanionCommandError.wrongTarget
        }
        if let existing = tabShowingConversation(payload.conversationID) { return existing }
        guard companionConversationsAvailable else { throw CompanionCommandError.conversationsUnavailable }
        let summary = try await companionConversationSummary(payload.conversationID)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }

        // Looked again: the lookup took a while.
        if let existing = tabShowingConversation(payload.conversationID) { return existing }
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            throw CompanionCommandError.wrongTarget
        }
        conversations.recordUsed()
        let result = try performCompanionMutation {
            if let target = bindableTab(in: workspace, tabID: tabID,
                                        replacing: payload.replacing) {
                try store.updateConversationSession(
                    workspaceID: workspaceID, tabGroupID: target.groupID, tabID: target.tabID
                ) {
                    $0.conversationID = summary.id
                    $0.agent = summary.agent
                    $0.baseFolder = summary.baseFolder
                    $0.folder = summary.folder
                    $0.title = summary.title
                }
                return RemoteConversationAttachResult(
                    workspaceID: workspaceID, groupID: target.groupID, tabID: target.tabID)
            }
            let destination = workspace.group(id: groupID) != nil ? groupID : workspace.focusedTabGroupID
            let newTabID = try store.addTab(
                to: workspaceID, tabGroupID: destination,
                content: .conversation(ConversationPaneSession(
                    conversationID: summary.id, agent: summary.agent, baseFolder: summary.baseFolder,
                    folder: summary.folder, title: summary.title)),
                selectsCreatedTab: false)
            return RemoteConversationAttachResult(
                workspaceID: workspaceID, groupID: destination, tabID: newTabID)
        }
        do {
            try conversations.memory.recordFolder(summary.folder, for: workspaceID)
        } catch {
            // The tab is bound and saved by now; only a suggestion for the next one is lost.
            ConversationCoordinator.log("Folder history was not saved: \(error.localizedDescription)")
        }
        observeConversationSummaries()
        if let pane = tab(workspaceID: result.workspaceID, tabGroupID: result.groupID,
                          tabID: result.tabID)?.conversationSession {
            refreshConversationModel(paneID: pane.paneID)
        }
        return result
    }

    private func tabShowingConversation(_ conversationID: String) -> RemoteConversationAttachResult? {
        for workspace in store.workspaces {
            for group in workspace.orderedGroups {
                for tab in group.tabs where tab.conversationSession?.conversationID == conversationID {
                    return RemoteConversationAttachResult(
                        workspaceID: workspace.id, groupID: group.id, tabID: tab.id)
                }
            }
        }
        return nil
    }

    /// The named tab, in whichever pane it is now, or the tab of the conversation being replaced.
    /// Neither is taken while this Mac is sending from it.
    private func bindableTab(
        in workspace: Workspace, tabID: TabID?, replacing: String?
    ) -> (groupID: TabGroupID, tabID: TabID)? {
        func free(where matches: (MyTermCore.Tab, ConversationPaneSession) -> Bool)
            -> (groupID: TabGroupID, tabID: TabID)? {
            for group in workspace.orderedGroups {
                for tab in group.tabs {
                    guard let pane = tab.conversationSession, matches(tab, pane),
                          conversations.model(for: pane.paneID)?.isSending != true else { continue }
                    return (group.id, tab.id)
                }
            }
            return nil
        }
        if let tabID, let named = free(where: { $0.id == tabID && $1.conversationID == nil }) { return named }
        guard let replacing else { return nil }
        return free { $1.conversationID == replacing }
    }

    // MARK: - Looking a conversation up

    /// Asked over a connection of its own, so the panes' session is left alone. Only the host's own
    /// not-found answer means the conversation is unknown; anything else can be tried again.
    private func companionConversationSummary(_ conversationID: String) async throws -> ConversationSummary {
        if let listed = conversations.summary(for: conversationID) { return listed }
        guard let transport = conversations.server?.makeTransport() else {
            throw CompanionConversationAttachError.hostUnavailable
        }
        defer { (transport as? ConversationSocketTransport)?.close() }
        let limit = conversations.lookupTimeout
        let name = Host.current().localizedName ?? "Mac"
        return try await withThrowingTaskGroup(of: ConversationSummary.self) { group in
            group.addTask {
                try await ConversationLookup(transport: transport, clientName: name).summary(of: conversationID)
            }
            group.addTask {
                try await Task.sleep(for: limit)
                throw CompanionConversationAttachError.hostUnavailable
            }
            defer { group.cancelAll() }
            guard let summary = try await group.next() else {
                throw CompanionConversationAttachError.hostUnavailable
            }
            return summary
        }
    }
}

/// One hello, one list and, for a conversation the list left out, its transcript.
private struct ConversationLookup: Sendable {
    let transport: any ConversationTransport
    let clientName: String

    private static let maximumPages = 200

    func summary(of conversationID: String) async throws -> ConversationSummary {
        var events = transport.events.makeAsyncIterator()
        var assembler = ConversationPartAssembler()

        func frame(_ body: some ConversationRequestBody) async throws -> ConversationFrame {
            let id = UUID().uuidString
            try await transport.send(try ConversationFrameCodec.frame(body, id: id))
            while let event = await events.next() {
                switch event {
                case .connected: continue
                case .disconnected: throw CompanionConversationAttachError.hostUnavailable
                case .frame(let part):
                    guard let whole = try assembler.accept(part),
                          let reply = ConversationReplyKind(rawValue: whole.kind) else { continue }
                    switch reply {
                    case .helloOk, .ok:
                        guard try JSONDecoder().decode(ReplyID.self, from: whole.payload).id == id else { continue }
                        return whole
                    case .error:
                        let failure = try JSONDecoder().decode(ConversationErrorReply.self, from: whole.payload)
                        guard failure.id == id else { continue }
                        if failure.code == .notFound { throw CompanionCommandError.wrongTarget }
                        throw CompanionConversationAttachError.hostUnavailable
                    case .event, .part, .listUpdate:
                        continue
                    }
                }
            }
            try Task.checkCancellation()
            throw CompanionConversationAttachError.hostUnavailable
        }

        func result<Value: Codable & Sendable>(
            _ body: some ConversationRequestBody, as: Value.Type
        ) async throws -> Value {
            try JSONDecoder().decode(ConversationOkReply<Value>.self, from: await frame(body).payload).result
        }

        // The socket is not writable until the transport says it has connected.
        var connected = false
        while !connected, let event = await events.next() {
            switch event {
            case .connected: connected = true
            case .disconnected, .frame: continue
            }
        }
        guard connected else {
            try Task.checkCancellation()
            throw CompanionConversationAttachError.hostUnavailable
        }
        _ = try await frame(ConversationRequest.Hello(
            client: ConversationClientInfo(name: clientName, kind: .mac)))
        let list = try await result(ConversationRequest.List(), as: ConversationListResult.self)
        if let listed = list.conversations.first(where: { $0.id == conversationID }) { return listed }

        var timeline = ConversationTimeline()
        for _ in 0..<Self.maximumPages {
            let after = timeline.lastSequence
            let page = try await result(
                ConversationRequest.Subscribe(conversation: conversationID, after: after),
                as: ConversationPage.self)
            timeline.apply(page.events)
            if page.live || timeline.lastSequence == after { break }
        }
        guard let summary = timeline.summary, summary.id == conversationID else {
            throw CompanionConversationAttachError.hostUnavailable
        }
        return summary
    }

    private struct ReplyID: Decodable { let id: String }
}
