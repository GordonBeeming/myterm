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

    func performCompanionCommandAwaitingTerminalStop(
        metadata: MessageMetadata,
        command: CommandParameters,
        peerSupportsConversations: Bool = false,
        peerSeesConversations: Bool = false
    ) async throws -> Data? {
        switch command.operation {
        case .workspaceClose:
            let payload: RemoteClosePayload = try decodeCompanionPayload(command.payload)
            try await closeCompanionWorkspaceAwaitingTerminalStop(
                try companionWorkspaceID(metadata), confirmedActiveProcesses: payload.confirmedActiveProcesses
            )
        case .tabClose:
            let payload: RemoteClosePayload = try decodeCompanionPayload(command.payload)
            let target = try companionTabTarget(metadata)
            try await closeCompanionTabAwaitingTerminalStop(
                workspaceID: target.workspaceID, groupID: target.groupID, tabID: target.tabID,
                confirmedActiveProcesses: payload.confirmedActiveProcesses
            )
        default:
            return try performCompanionCommand(
                metadata: metadata, command: command,
                peerSupportsConversations: peerSupportsConversations,
                peerSeesConversations: peerSeesConversations)
        }
        return nil
    }

    /// `peerSeesConversations` says which tab list the peer's positions count in.
    func performCompanionCommand(
        metadata: MessageMetadata,
        command: CommandParameters,
        peerSupportsConversations: Bool = false,
        peerSeesConversations: Bool = false
    ) throws -> Data? {
        switch command.operation {
        case .browserInteract, .browserCookiePull, .browserCookiePush:
            throw CompanionCommandError.unsupportedOperation
        case .snippetUpsert:
            guard command.payload.count <= 96 * 1_024 else { throw CompanionCommandError.invalidPayload }
            let snippet: TerminalSnippet = try decodeCompanionPayload(command.payload)
            if let existing = terminalSnippetStore.snippets.first(where: { $0.id == snippet.id }),
               let existingWorkspaceID = existing.workspaceID {
                guard metadata.workspaceID == existingWorkspaceID else { throw CompanionCommandError.wrongTarget }
            }
            if let workspaceID = snippet.workspaceID {
                guard metadata.workspaceID == workspaceID,
                      store.workspaces.contains(where: { $0.id.rawValue == workspaceID }) else {
                    throw CompanionCommandError.wrongTarget
                }
            }
            guard terminalSnippetStore.save(snippet) else { throw CompanionCommandError.invalidPayload }
            return try encodeCompanionResult(terminalSnippetStore.snippets)

        case .snippetDelete:
            guard command.payload.count <= 1_024 else { throw CompanionCommandError.invalidPayload }
            let payload: RemoteIdentifierResult = try decodeCompanionPayload(command.payload)
            if let entry = terminalSnippetStore.snippets.first(where: { $0.id == payload.id }),
               let workspaceID = entry.workspaceID {
                guard metadata.workspaceID == workspaceID else { throw CompanionCommandError.wrongTarget }
            }
            terminalSnippetStore.remove(payload.id)
            return try encodeCompanionResult(terminalSnippetStore.snippets)

        case .workspaceCreate:
            let payload: RemoteWorkspaceCreatePayload = try decodeCompanionPayload(command.payload)
            if let folderID = payload.folderID {
                guard store.folders.contains(where: { $0.id == folderID }) else {
                    throw CompanionCommandError.wrongTarget
                }
            }
            let id = try createCompanionWorkspace(title: payload.title, folderID: payload.folderID,
                sourceWorkspaceID: metadata.workspaceID.map { WorkspaceID(rawValue: $0) })
            return try encodeCompanionResult(RemoteIdentifierResult(id: id.rawValue))

        case .workspaceRename:
            let workspaceID = try companionWorkspaceID(metadata)
            let payload: RemoteRenamePayload = try decodeCompanionPayload(command.payload)
            guard let title = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.utf8.count <= 256 else {
                throw CompanionCommandError.invalidPayload
            }
            try performCompanionMutation { try store.renameWorkspace(workspaceID, title: title) }
            return nil

        case .workspaceClose:
            let payload: RemoteClosePayload = try decodeCompanionPayload(command.payload)
            try closeCompanionWorkspace(
                try companionWorkspaceID(metadata),
                confirmedActiveProcesses: payload.confirmedActiveProcesses
            )
            return nil

        case .workspaceReorder:
            let workspaceID = try companionWorkspaceID(metadata)
            let payload: RemoteReorderPayload = try decodeCompanionPayload(command.payload)
            let workspace = try companionWorkspace(workspaceID)
            let beforeID = payload.beforeID.map(WorkspaceID.init(rawValue:))
            if let beforeID { _ = try companionWorkspace(beforeID) }
            try performCompanionMutation {
                try store.moveWorkspace(workspaceID, to: workspace.folderID, before: beforeID)
            }
            return nil

        case .workspaceMove:
            let workspaceID = try companionWorkspaceID(metadata)
            let payload: RemoteWorkspaceMovePayload = try decodeCompanionPayload(command.payload)
            if let folderID = payload.destinationFolderID,
               !store.folders.contains(where: { $0.id == folderID }) {
                throw CompanionCommandError.wrongTarget
            }
            let workspace = try companionWorkspace(workspaceID)
            if let beforeID = payload.beforeWorkspaceID {
                let before = try companionWorkspace(beforeID)
                guard before.id != workspaceID,
                      before.folderID == payload.destinationFolderID,
                      before.isPinned == workspace.isPinned else {
                    throw CompanionCommandError.wrongTarget
                }
            }
            try performCompanionMutation {
                try store.moveWorkspace(
                    workspaceID,
                    to: payload.destinationFolderID,
                    before: payload.beforeWorkspaceID
                )
                applyResolvedRuntimeSettings(to: [workspaceID])
            }
            return nil

        case .workspacePin:
            let payload: RemoteBooleanPayload = try decodeCompanionPayload(command.payload)
            try performCompanionMutation {
                try store.setWorkspacePinned(try companionWorkspaceID(metadata), isPinned: payload.value)
            }
            return nil

        case .workspaceColor:
            let payload: RemoteColorPayload = try decodeCompanionPayload(command.payload)
            let color = try payload.value.map {
                guard let color = WorkspaceColor(rawValue: $0) else {
                    throw CompanionCommandError.invalidPayload
                }
                return color
            }
            try performCompanionMutation {
                try store.setWorkspaceColor(try companionWorkspaceID(metadata), color: color)
            }
            return nil

        case .folderCreate:
            let payload: RemoteFolderCreatePayload = try decodeCompanionPayload(command.payload)
            let title: String
            if let requested = payload.title {
                title = requested.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                var number = 1
                let used = Set(store.folders.map(\.title))
                while used.contains("Folder \(number)") { number += 1 }
                title = "Folder \(number)"
            }
            guard !title.isEmpty, title.utf8.count <= 256 else {
                throw CompanionCommandError.invalidPayload
            }
            let id = try performCompanionMutation {
                try store.createFolder(title: title, color: payload.color)
            }
            return try encodeCompanionResult(RemoteIdentifierResult(id: id.rawValue))

        case .folderRename:
            let folderID = try companionFolderID(metadata)
            let payload: RemoteRenamePayload = try decodeCompanionPayload(command.payload)
            guard let title = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, title.utf8.count <= 256 else {
                throw CompanionCommandError.invalidPayload
            }
            try performCompanionMutation { try store.renameFolder(folderID, title: title) }
            return nil

        case .folderClose:
            _ = try decodeCompanionPayload(command.payload) as RemoteEmptyPayload
            let folderID = try companionFolderID(metadata)
            let affected = Set(store.workspaces.filter { $0.folderID == folderID }.map(\.id))
            try performCompanionMutation {
                try store.removeFolder(folderID)
                for workspaceID in affected {
                    if let workspace = store.workspaces.first(where: { $0.id == workspaceID }) {
                        restoreCompanionRuntimeSettings(in: workspace)
                    }
                }
            }
            return nil

        case .folderReorder:
            let folderID = try companionFolderID(metadata)
            let payload: RemoteReorderPayload = try decodeCompanionPayload(command.payload)
            let beforeID = payload.beforeID.map(WorkspaceFolderID.init(rawValue:))
            if let beforeID, !store.folders.contains(where: { $0.id == beforeID }) {
                throw CompanionCommandError.wrongTarget
            }
            try performCompanionMutation { try store.moveFolder(folderID, before: beforeID) }
            return nil

        case .folderColor:
            let payload: RemoteColorPayload = try decodeCompanionPayload(command.payload)
            guard let raw = payload.value, let color = WorkspaceFolderColor(rawValue: raw) else {
                throw CompanionCommandError.invalidPayload
            }
            try performCompanionMutation {
                try store.setFolderColor(try companionFolderID(metadata), color: color)
            }
            return nil

        case .tabCreate:
            let workspaceID = try companionWorkspaceID(metadata)
            let groupID = try companionGroupID(metadata, workspaceID: workspaceID)
            let payload: RemoteTabCreatePayload = try decodeCompanionPayload(command.payload)
            if payload.kind == .conversation, !peerSupportsConversations {
                throw CompanionCommandError.unsupportedOperation
            }
            let id = try createCompanionTab(workspaceID: workspaceID, groupID: groupID, payload: payload)
            return try encodeCompanionResult(RemoteIdentifierResult(id: id.rawValue))

        case .tabRename:
            let target = try companionTabTarget(metadata)
            let payload: RemoteRenamePayload = try decodeCompanionPayload(command.payload)
            if let title = payload.title, title.utf8.count > 256 {
                throw CompanionCommandError.invalidPayload
            }
            try performCompanionMutation {
                try store.renameTab(
                    workspaceID: target.workspaceID,
                    tabGroupID: target.groupID,
                    tabID: target.tabID,
                    customTitle: payload.title
                )
            }
            return nil

        case .tabClose:
            let payload: RemoteClosePayload = try decodeCompanionPayload(command.payload)
            let target = try companionTabTarget(metadata)
            try closeCompanionTab(
                workspaceID: target.workspaceID,
                groupID: target.groupID,
                tabID: target.tabID,
                confirmedActiveProcesses: payload.confirmedActiveProcesses
            )
            return nil

        case .tabReorder:
            let target = try companionTabTarget(metadata)
            let payload: RemoteTabIndexPayload = try decodeCompanionPayload(command.payload)
            let group = try companionGroup(target.groupID, workspaceID: target.workspaceID)
            try performCompanionMutation {
                try store.reorderTab(
                    workspaceID: target.workspaceID,
                    tabGroupID: target.groupID,
                    tabID: target.tabID,
                    to: peerSeesConversations ? payload.index : group.index(forCompanionIndex: payload.index)
                )
            }
            return nil

        case .tabMove:
            let target = try companionTabTarget(metadata)
            let payload: RemoteTabMovePayload = try decodeCompanionPayload(command.payload)
            let destination = try companionGroup(payload.destinationGroupID, workspaceID: target.workspaceID)
            try moveCompanionTab(
                workspaceID: target.workspaceID,
                sourceGroupID: target.groupID,
                tabID: target.tabID,
                destinationGroupID: payload.destinationGroupID,
                index: payload.index.map {
                    peerSeesConversations ? $0 : destination.index(forCompanionIndex: $0)
                }
            )
            return nil

        case .tabSplit:
            let target = try companionTabTarget(metadata)
            let payload: RemoteTabSplitPayload = try decodeCompanionPayload(command.payload)
            _ = try companionGroup(payload.targetGroupID, workspaceID: target.workspaceID)
            let groupID = try splitCompanionTab(
                workspaceID: target.workspaceID,
                sourceGroupID: target.groupID,
                tabID: target.tabID,
                targetGroupID: payload.targetGroupID,
                edge: payload.edge
            )
            return try encodeCompanionResult(RemoteIdentifierResult(id: groupID.rawValue))

        case .settingsUpdate:
            let payload: RemoteSettingsUpdatePayload = try decodeCompanionPayload(command.payload)
            try applyCompanionSettings(payload)
            return nil

        case .markRead:
            _ = try decodeCompanionPayload(command.payload) as RemoteEmptyPayload
            let target = try companionTabTarget(metadata)
            markAsRead(tabID: target.tabID)
            return nil

        // Handled by CompanionHostModel, which is where the paired peer's identity is known.
        case .conversationAttach, .folderPin, .tabPin, .tabColor, .notificationRegister, .notificationRevoke,
             .terminalPasteImage, .terminalPasteImageChunk, .terminalAbortImage, .diagnosticsUpload:
            throw CompanionCommandError.unsupportedOperation
        }
    }

    private func restoreCompanionRuntimeSettings(in workspace: Workspace) {
        for tab in workspace.allTabs {
            guard let sessionID = tab.terminalSession?.id,
                  let settings = try? store.resolvedSettings(for: workspace.id) else { continue }
            terminalSessions[sessionID]?.apply(runtimeConfiguration: runtimeConfiguration(for: settings))
        }
    }

    private func companionWorkspaceID(_ metadata: MessageMetadata) throws -> WorkspaceID {
        guard let raw = metadata.workspaceID else { throw CompanionCommandError.wrongTarget }
        let id = WorkspaceID(rawValue: raw)
        guard store.workspaces.contains(where: { $0.id == id }) else {
            throw CompanionCommandError.wrongTarget
        }
        return id
    }

    private func companionWorkspace(_ id: WorkspaceID) throws -> Workspace {
        guard let workspace = store.workspaces.first(where: { $0.id == id }) else {
            throw CompanionCommandError.wrongTarget
        }
        return workspace
    }

    private func companionFolderID(_ metadata: MessageMetadata) throws -> WorkspaceFolderID {
        guard let raw = metadata.folderID else { throw CompanionCommandError.wrongTarget }
        let id = WorkspaceFolderID(rawValue: raw)
        guard store.folders.contains(where: { $0.id == id }) else {
            throw CompanionCommandError.wrongTarget
        }
        return id
    }

    private func companionGroupID(
        _ metadata: MessageMetadata,
        workspaceID: WorkspaceID
    ) throws -> TabGroupID {
        guard let raw = metadata.groupID else { throw CompanionCommandError.wrongTarget }
        let id = TabGroupID(rawValue: raw)
        _ = try companionGroup(id, workspaceID: workspaceID)
        return id
    }

    private func companionGroup(_ id: TabGroupID, workspaceID: WorkspaceID) throws -> TabGroup {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let group = workspace.group(id: id) else {
            throw CompanionCommandError.wrongTarget
        }
        return group
    }

    private func companionTabTarget(
        _ metadata: MessageMetadata
    ) throws -> (workspaceID: WorkspaceID, groupID: TabGroupID, tabID: TabID) {
        let workspaceID = try companionWorkspaceID(metadata)
        let groupID = try companionGroupID(metadata, workspaceID: workspaceID)
        guard let raw = metadata.tabID else { throw CompanionCommandError.wrongTarget }
        let tabID = TabID(rawValue: raw)
        let group = try companionGroup(groupID, workspaceID: workspaceID)
        guard group.tabs.contains(where: { $0.id == tabID }) else {
            throw CompanionCommandError.wrongTarget
        }
        return (workspaceID, groupID, tabID)
    }

    private func decodeCompanionPayload<Value: Decodable>(_ data: Data) throws -> Value {
        guard !data.isEmpty, data.count <= 256 * 1_024 else {
            throw CompanionCommandError.invalidPayload
        }
        do { return try JSONDecoder().decode(Value.self, from: data) }
        catch { throw CompanionCommandError.invalidPayload }
    }

    private func encodeCompanionResult<Value: Encodable>(_ value: Value) throws -> Data {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 256 * 1_024 else { throw CompanionCommandError.invalidPayload }
        return data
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
