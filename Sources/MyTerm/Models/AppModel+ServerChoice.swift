import Foundation
import MyTermCore
import MyTermRemote

/// Where a new tab, split or workspace goes. `.focused` follows the pane in front.
enum ServerTarget: Equatable {
    case focused
    /// nil is this Mac.
    case server(String?)
}

/// The servers a person can be asked to choose between: none unless there is more than one.
struct ServerChoice: Equatable {
    struct Option: Identifiable, Equatable {
        /// nil is this Mac.
        let serverID: String?
        let name: String
        var id: String { serverID ?? "" }
    }

    let options: [Option]

    init(servers: [AccountLayout.Server], localServerID: String?) {
        let others = servers.filter { $0.id != localServerID }
        guard !others.isEmpty, localServerID != nil else {
            options = []
            return
        }
        options = [Option(serverID: nil, name: "This Mac")]
            + others.map { Option(serverID: $0.id, name: $0.name) }
    }
}

enum ServerPlacement: Equatable {
    case tab(WorkspaceID, TabGroupID)
    case split(WorkspaceID, TabGroupID, PaneEdge)
    case workspace(WorkspaceFolderID?)
}

extension AppModel {
    /// The name to show on a tab of another server; nil for this Mac's own.
    func otherServerName(of tab: Tab) -> String? {
        otherServerID(tab.serverID).map(remotePanes.name(of:))
    }

    /// What a tab says after its title: the server it is on, or that it shows a copy of a file there.
    func tabServerLabel(of tab: Tab) -> String? {
        if let name = otherServerName(of: tab) { return name }
        guard let serverID = remotePanes.copiedFrom(tab) else { return nil }
        return "\(remotePanes.name(of: serverID)) · read-only"
    }

    /// What a narrow tab can still say of a copy, where the full label has no room.
    func tabShortLabel(of tab: Tab) -> String? {
        otherServerName(of: tab) == nil && remotePanes.copiedFrom(tab) != nil ? "read-only" : nil
    }

    /// Said above a copy's page, because a tab is too narrow to say it.
    func copyNotice(for tab: Tab) -> String? {
        guard otherServerName(of: tab) == nil, let serverID = remotePanes.copiedFrom(tab) else { return nil }
        return "Read-only copy of a file on \(remotePanes.name(of: serverID)). Changes aren’t saved back."
    }

    var serverChoice: ServerChoice {
        ServerChoice(servers: remotePanes.servers, localServerID: remotePanes.localServerID)
    }

    /// The other server a new pane should be on, or nil for this Mac.
    func resolveServer(_ target: ServerTarget, in tabGroupID: TabGroupID? = nil) -> String? {
        switch target {
        case .server(let serverID):
            return otherServerID(serverID)
        case .focused:
            let workspace = selectedWorkspace
            let group = workspace.group(id: tabGroupID ?? workspace.focusedTabGroupID)
            return otherServerID(group?.selectedTab.serverID)
        }
    }

    /// The folder a neighbouring tab on the same server is in; nil leaves it to the server.
    private func directory(onServer serverID: String, near placement: ServerPlacement) -> String? {
        let source: Tab? = switch placement {
        case .tab(let workspaceID, let groupID), .split(let workspaceID, let groupID, _):
            store.workspaces.first { $0.id == workspaceID }?.group(id: groupID)?.selectedTab
        case .workspace:
            selectedWorkspace.focusedTabGroup?.selectedTab
        }
        guard let source, source.serverID == serverID else { return nil }
        let path = source.terminalSession?.workingDirectory?.path ?? source.conversationSession?.folder
        return path?.isEmpty == false ? path : nil
    }

    /// Opens a terminal, browser or conversation on another server.
    @discardableResult
    func open(
        _ kind: NewPaneContent, onOtherServer serverID: String, at placement: ServerPlacement,
        directory requested: String? = nil
    ) -> Task<Void, Never> {
        let directory = requested ?? directory(onServer: serverID, near: placement)
        return Task { [weak self] in
            guard let self else { return }
            do {
                guard kind == .terminal else {
                    try add(kind, serverID: serverID, at: placement, directory: directory, session: nil)
                    return
                }
                let session = try await remotePanes.launch(on: serverID, directory: directory)
                do {
                    try add(kind, serverID: serverID, at: placement, directory: directory, session: session)
                } catch {
                    // A shell nothing shows would run for ever.
                    try await remotePanes.stop(session: session, on: serverID)
                    throw error
                }
            } catch {
                present(error)
            }
        }
    }

    private func add(
        _ kind: NewPaneContent, serverID: String, at placement: ServerPlacement,
        directory: String?, session: UUID?
    ) throws {
        let workspaceID: WorkspaceID
        try performCompanionMutation {
            switch placement {
            case .tab(let id, let groupID):
                let content = try remoteContent(kind, serverID: serverID, workspaceID: id, directory: directory)
                _ = try store.addTab(to: id, tabGroupID: groupID, content: content,
                                     serverID: serverID, serverSessionID: session?.uuidString)
                restoreSplitLayoutIfFocusing(workspaceID: id, tabGroupID: groupID)
            case .split(let id, let groupID, let edge):
                let content = try remoteContent(kind, serverID: serverID, workspaceID: id, directory: directory)
                let split = try store.splitTabGroup(
                    workspaceID: id, tabGroupID: groupID, edge: edge, content: content,
                    serverID: serverID, serverSessionID: session?.uuidString)
                restoreSplitLayoutIfFocusing(workspaceID: id, tabGroupID: split.tabGroupID)
            case .workspace(let folderID):
                // Said before a workspace is made for it. The rest of what it holds is the new
                // workspace's own, its browser profile most of all.
                if kind == .conversation, !store.globalSettings.usesConversations {
                    throw ConversationSettingError.noServer
                }
                let id = try store.createWorkspace(
                    title: nextWorkspaceTitle(), folderID: folderID ?? selectedWorkspace.folderID)
                exitPaneFullScreen()
                guard let workspace = store.workspaces.first(where: { $0.id == id }),
                      let placeholder = workspace.selectedTab else {
                    throw AppModelError.workspaceUnavailable(id)
                }
                let content = try remoteContent(kind, serverID: serverID, workspaceID: id, directory: directory)
                let groupID = workspace.focusedTabGroupID
                _ = try store.addTab(to: id, tabGroupID: groupID, content: content,
                                     serverID: serverID, serverSessionID: session?.uuidString)
                _ = try store.closeTab(workspaceID: id, tabGroupID: groupID, tabID: placeholder.id)
            }
        }
        switch placement {
        case .tab(let id, _), .split(let id, _, _): workspaceID = id
        case .workspace: workspaceID = store.selectedWorkspaceID
        }
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else { return }
        restoreRuntimeObjects(in: workspace)
        if let tab = workspace.selectedTab { focusContent(of: tab) }
    }

    private func remoteContent(
        _ kind: NewPaneContent, serverID: String, workspaceID: WorkspaceID, directory: String?
    ) throws -> TabContent {
        let settings = try store.resolvedSettings(for: workspaceID)
        switch kind {
        case .terminal:
            return .terminal(TerminalSession(workingDirectory: directory.map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }))
        case .browser:
            guard let url = Self.browserStartPage,
                  let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.defaultBrowserURLInvalid
            }
            return .browser(BrowserSession(url: url, profile: browserDataProfileResolver.resolve(
                scope: settings.browserDataScope, workspace: workspace)))
        case .conversation:
            guard store.globalSettings.usesConversations else { throw ConversationSettingError.noServer }
            let coordinator = conversationCoordinator(forServer: serverID)
            coordinator.start()
            return conversationContent(
                on: coordinator, settings: settings, workspaceID: workspaceID, folder: directory ?? "")
        }
    }
}
