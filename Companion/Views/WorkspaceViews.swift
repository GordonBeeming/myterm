import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct WorkspaceDetail: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("workspacePresentation") private var workspacePresentation = WorkspacePresentationStyle.adaptive.rawValue
    let scene: SceneModel
    @State private var browserRenameRoute: BrowserRoute?
    @State private var browserRenameTitle = ""
    @State private var isCreatingTab = false
    @State private var newTab: NewTabRequest?
    @AppStorage(CompanionConversationServer.settingKey)
    private var usesConversations = CompanionConversationServer.settingDefault

    var body: some View {
        Group {
            if let workspace {
                Group {
                    if workspacePresentation != WorkspacePresentationStyle.terminalList.rawValue,
                       horizontalSizeClass != .regular || workspace.layout != nil {
                        AdaptiveWorkspaceView(scene: scene, workspace: workspace)
                            .id(workspace.id)
                    } else {
                        // Only the list needs new-tab buttons in the toolbar. The adaptive view
                        // carries them in each pane's own menu, where the pane they affect is the
                        // one on screen rather than whichever happens to be first.
                        terminalList(workspace)
                            .navigationTitle(workspace.title)
                            .toolbar {
                                ToolbarItemGroup(placement: .primaryAction) {
                                    if usesConversations, scene.projection?.offersConversations == true {
                                        Button("New conversation", systemImage: RemoteTabKind.conversation.companionSymbol) {
                                            requestTab(.conversation)
                                        }
                                        .disabled(isCreatingTab)
                                    }
                                    Button("New terminal", systemImage: "plus.rectangle.on.rectangle") {
                                        requestTab(.terminal)
                                    }
                                    .disabled(isCreatingTab)
                                    Button("New browser tab", systemImage: "globe.badge.chevron.backward") {
                                        requestTab(.browser)
                                    }
                                    .disabled(isCreatingTab)
                                }
                            }
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Manage workspace", systemImage: "folder.badge.gearshape") {
                            scene.sheet = .workspaceActions(workspace.id.rawValue)
                        }
                        .accessibilityIdentifier("manage-workspace")
                        .accessibilityValue(workspace.title)
                    }
                }
            } else {
                ContentUnavailableView("Choose a workspace", systemImage: "terminal")
            }
        }
        .serverChooser($newTab, account: scene.account) { request, serverID in
            Task { await createTab(request, on: serverID) }
        }
        .onChange(of: workspacePresentation) { _, _ in
            scene.path.removeAll()
        }
        .alert("Rename browser tab", isPresented: Binding(
            get: { browserRenameRoute != nil },
            set: { if !$0 { browserRenameRoute = nil } }
        )) {
            TextField("Name", text: $browserRenameTitle)
            Button("Rename") {
                guard let route = browserRenameRoute else { return }
                Task { await renameBrowser(route) }
            }
            .disabled(browserRenameTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter the name shown for this browser tab everywhere.")
        }
    }

    private func terminalList(_ workspace: RemoteWorkspaceItem) -> some View {
        List {
            ForEach(workspace.groups, id: \.id) { group in
                Section("Terminal group") {
                    ForEach(group.tabs, id: \.id) { tab in
                        Button {
                            Task { await open(tab: tab, group: group) }
                        } label: {
                            TabProjectionRow(tab: tab, server: scene.paneServerLabel(forTab: tab.id))
                        }
                        .buttonStyle(.plain)
                        .contextMenu { tabMenu(tab: tab, group: group) }
                    }
                }
            }
        }
    }


    private var workspace: RemoteWorkspaceItem? {
        let id = scene.selectedWorkspaceID
        return scene.projection?.workspaces.first { $0.id.rawValue == id }
    }

    private func open(tab: RemoteTabProjection, group: RemoteTabGroupProjection) async {
        guard let workspace else { return }
        scene.setSecondaryTerminal(nil)
        switch tab.kind {
        case .terminal:
            guard let route = scene.terminalRoute(for: tab, groupID: group.id, workspaceID: workspace.id) else { return }
            scene.path.append(.terminal(route))
        case .browser:
            guard let route = scene.browserRoute(for: tab, groupID: group.id, workspaceID: workspace.id) else { return }
            scene.path.append(.browser(route))
        case .conversation:
            guard let route = scene.conversationRoute(for: tab) else { return }
            scene.path.append(.conversation(route))
        }
    }

    @ViewBuilder
    private func tabMenu(tab: RemoteTabProjection, group: RemoteTabGroupProjection) -> some View {
        // A conversation is titled by its server from the transcript.
        if tab.kind != .conversation {
            renameButton(tab: tab, group: group)
        } else if let workspace {
            TabMoveButtons(scene: scene, tabID: tab.id, group: group, groups: workspace.groups)
        }
    }

    private func renameButton(tab: RemoteTabProjection, group: RemoteTabGroupProjection) -> some View {
        Button("Rename") {
            guard let workspace else { return }
            if let route = scene.terminalRoute(for: tab, groupID: group.id, workspaceID: workspace.id) {
                scene.sheet = .terminalActions(route)
            } else if let route = scene.browserRoute(for: tab, groupID: group.id, workspaceID: workspace.id) {
                browserRenameTitle = tab.title
                browserRenameRoute = route
            }
        }
    }

    private func renameBrowser(_ route: BrowserRoute) async {
        do {
            try await scene.renameTab(TabID(rawValue: route.tabID), to: browserRenameTitle)
            browserRenameRoute = nil
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private func requestTab(_ kind: RemoteTabKind) {
        // The list shows every pane's tabs, so the first pane is the least surprising target.
        guard let workspace, let group = workspace.groups.first else {
            scene.errorMessage = "This workspace has no pane to add a tab to."
            return
        }
        newTab = NewTabRequest(kind: kind, groupID: group.id, workspaceID: workspace.id)
    }

    private func createTab(_ request: NewTabRequest, on serverID: String) async {
        guard !isCreatingTab else { return }
        isCreatingTab = true
        defer { isCreatingTab = false }
        do {
            let tabID = try await scene.createTab(request.kind, in: request.groupID, of: request.workspaceID,
                                                  on: serverID)
            guard request.kind == .conversation, scene.path.isEmpty,
                  let route = scene.account?.conversationRoute(tabID: tabID.rawValue) else { return }
            // Its composer is the point of making one, and the list shows only what is pushed.
            scene.path = [.conversation(route)]
        } catch { scene.errorMessage = error.localizedDescription }
    }
}

/// Moving a tab that has no actions sheet of its own.
struct TabMoveButtons: View {
    let scene: SceneModel
    let tabID: TabID
    let group: RemoteTabGroupProjection
    let groups: [RemoteTabGroupProjection]

    var body: some View {
        let index = group.tabs.firstIndex { $0.id == tabID }
        if let index, index > 0 {
            Button("Move earlier", systemImage: "arrow.up") {
                Task { await scene.moveTab(tabID, toIndex: index - 1) }
            }
        }
        if let index, index < group.tabs.count - 1 {
            Button("Move later", systemImage: "arrow.down") {
                Task { await scene.moveTab(tabID, toIndex: index + 1) }
            }
        }
        ForEach(Array(groups.enumerated()), id: \.element.id) { number, other in
            if other.id != group.id {
                Button("Move to group \(number + 1)", systemImage: "rectangle.split.2x1") {
                    Task { await scene.moveTab(tabID, toGroup: other.id) }
                }
            }
        }
    }
}

private struct TabProjectionRow: View {
    let tab: RemoteTabProjection
    var server: String?

    var body: some View {
        HStack {
            Image(systemName: tab.kind.companionSymbol)
            VStack(alignment: .leading, spacing: 3) {
                Text(tab.title)
                if let path = tab.workingDirectory?.path(percentEncoded: false) {
                    Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let folder = tab.conversation?.folder {
                    Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                } else if let url = tab.browserURL {
                    Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let activity = tab.agentActivity, activity.showsCook {
                // The same cook as the Mac tab, so a state looks the same on both screens.
                AgentChefBadge(state: activity, side: 20)
                    .accessibilityRepresentation { Text(activity.attentionDescription) }
            }
            if tab.isRunning == false { Text("Ended").font(.caption).foregroundStyle(.secondary) }
        }
        .contentShape(Rectangle())
    }
}

struct BrowserMetadataView: View {
    let scene: SceneModel
    let route: BrowserRoute
    var embedded = false
    @State private var running: [String]?
    @State private var tabIndex = 0

    var body: some View {
        Group {
            if embedded {
                browser
            } else {
                browser
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { browserActions }
            }
        }
        .closeConfirmation($running, title: "Close active browser tab?") {
            Task { await close(confirmed: true) }
        }
    }

    @ViewBuilder
    private var browser: some View {
        if let problem = scene.serverProblem(route.serverID) {
            ContentUnavailableView(problem, systemImage: "network.slash",
                                   description: Text("This tab resumes once the server is ready."))
        } else {
            RemoteBrowserView(scene: scene, route: route) {
                embedded ? AnyView(browserActions.labelStyle(.iconOnly)) : AnyView(EmptyView())
            }
            .id(route)
        }
    }

    private var browserActions: some View {
        Menu("Browser actions", systemImage: "globe") {
            Stepper("Position \(tabIndex + 1)", value: $tabIndex, in: 0...255)
            Button("Move to position") {
                let tabID = route.tabID
                let index = tabIndex
                Task { await edit { try $0.reorderTab(tabID, to: index) } }
            }
            ForEach(Array(destinationGroups.enumerated()), id: \.element.id) { index, group in
                Button("Move to group \(index + 1)") {
                    let tabID = route.tabID
                    let groupID = group.id.rawValue
                    Task { await edit { try $0.moveTab(tabID, toGroup: groupID) } }
                }
            }
            Button("Close tab", role: .destructive) { Task { await close(confirmed: false) } }
        }
    }

    private func close(confirmed: Bool) async {
        do {
            switch try await scene.closeTab(TabID(rawValue: route.tabID), confirmed: confirmed) {
            case .closed: running = nil
            case let .needsConfirmation(names): running = names
            }
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private var destinationGroups: [RemoteTabGroupProjection] {
        scene.projection?.workspaces.first(where: { $0.id.rawValue == route.workspaceID })?
            .groups.filter { $0.id.rawValue != route.groupID } ?? []
    }

    private func edit(_ change: @escaping @Sendable (inout AccountLayout) throws -> Void) async {
        do {
            guard let account = scene.account else { throw AccountModelError.notConnected }
            try await account.edit(change)
        } catch { scene.errorMessage = error.localizedDescription }
    }
}

struct WorkspaceActionsView: View {
    let scene: SceneModel
    let workspaceID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var isSubmitting = false
    @State private var actionError: String?
    @State private var running: [String]?
    @State private var color = ""
    @State private var destinationFolderID = ""

    var body: some View {
        NavigationStack {
            Form {
                if workspace == nil {
                    Text("This workspace is no longer available.").foregroundStyle(.secondary)
                }
                if isSubmitting { ProgressView("Saving…") }
                if let actionError { Text(actionError).foregroundStyle(.red).accessibilityIdentifier("workspace-action-error") }
                Section("Workspace") {
                    TextField("Name", text: $title)
                    Button("Rename workspace") {
                        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        let id = workspaceID
                        Task { await edit(dismisses: true) { try $0.updateWorkspace(id) { $0.title = title } } }
                    }
                    .disabled(!RenameRule.accepts(title))
                    if RenameRule.isTooLong(title) {
                        Text("This name is too long. Shorten it before renaming.").font(.footnote).foregroundStyle(.red)
                    }
                    Button("Pin or unpin") {
                        let id = workspaceID
                        Task { await edit { try $0.updateWorkspace(id) { $0.isPinned.toggle() } } }
                    }
                    Picker("Color", selection: $color) {
                        Text("Default").tag("")
                        ForEach(WorkspaceColor.allCases, id: \.rawValue) { value in
                            Text(value.rawValue.capitalized).tag(value.rawValue)
                        }
                    }
                    Button("Apply color") {
                        let value = color.isEmpty ? nil : color
                        let id = workspaceID
                        Task { await edit { try $0.updateWorkspace(id) { $0.color = value } } }
                    }
                    Picker("Folder", selection: $destinationFolderID) {
                        Text("Top level").tag("")
                        ForEach(scene.projection?.folders ?? [], id: \.id) { folder in
                            Text(folder.title).tag(folder.id.rawValue.uuidString)
                        }
                    }
                    Button("Move workspace") {
                        let folder = UUID(uuidString: destinationFolderID)
                        let id = workspaceID
                        Task { await edit { try $0.moveWorkspace(id, toFolder: folder) } }
                    }
                    Menu("Reorder workspace") {
                        ForEach(otherWorkspaces, id: \.id) { target in
                            Button("Before \(target.title)") { reorder(before: target.id.rawValue) }
                        }
                        Button("Move to end") { reorder(before: nil) }
                    }
                    Button("Close workspace", role: .destructive) { Task { await close(confirmed: false) } }
                }
            }
            .disabled(workspace == nil || isSubmitting)
            .navigationTitle("Workspace actions")
            .toolbar { Button("Done") { dismiss() }.disabled(isSubmitting) }
            .interactiveDismissDisabled(isSubmitting)
            .onAppear {
                title = workspace?.title ?? ""
                color = workspace?.color?.rawValue ?? ""
                destinationFolderID = workspace?.folderID?.rawValue.uuidString ?? ""
            }
            .closeConfirmation($running, title: "Close active workspace?") {
                Task { await close(confirmed: true) }
            }
        }
    }

    private var workspace: RemoteWorkspaceItem? {
        scene.projection?.workspaces.first { $0.id.rawValue == workspaceID }
    }

    private var otherWorkspaces: [RemoteWorkspaceItem] {
        scene.projection?.workspaces.filter { $0.id.rawValue != workspaceID } ?? []
    }

    private func reorder(before target: UUID?) {
        let id = workspaceID
        Task { await edit { try $0.reorderWorkspace(id, before: target) } }
    }

    private func edit(dismisses: Bool = false,
                      _ change: @escaping @Sendable (inout AccountLayout) throws -> Void) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        actionError = nil
        do {
            guard let account = scene.account else { throw AccountModelError.notConnected }
            try await account.edit(change)
            if dismisses { dismiss() }
        } catch { actionError = error.localizedDescription }
    }

    private func close(confirmed: Bool) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        actionError = nil
        do {
            switch try await scene.closeWorkspace(WorkspaceID(rawValue: workspaceID), confirmed: confirmed) {
            case .closed: dismiss()
            case let .needsConfirmation(names): running = names
            }
        } catch { actionError = error.localizedDescription }
    }
}

struct FolderActionsView: View {
    let scene: SceneModel
    let folderID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var isSubmitting = false
    @State private var actionError: String?
    @State private var color = WorkspaceColor.blue.rawValue

    var body: some View {
        NavigationStack {
            Form {
                if folder == nil { Text("This folder is no longer available.").foregroundStyle(.secondary) }
                if isSubmitting { ProgressView("Saving…") }
                if let actionError { Text(actionError).foregroundStyle(.red).accessibilityIdentifier("folder-action-error") }
                TextField("Folder name", text: $title)
                Button("Rename folder") {
                    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let id = folderID
                    Task { await edit { try $0.updateFolder(id) { $0.title = title } } }
                }
                .disabled(!RenameRule.accepts(title))
                if RenameRule.isTooLong(title) {
                    Text("This name is too long. Shorten it before renaming.").font(.footnote).foregroundStyle(.red)
                }
                Picker("Color", selection: $color) {
                    ForEach(WorkspaceColor.allCases, id: \.rawValue) { value in
                        Text(value.rawValue.capitalized).tag(value.rawValue)
                    }
                }
                Button("Apply color") {
                    let value = color
                    let id = folderID
                    Task { await edit { try $0.updateFolder(id) { $0.color = value } } }
                }
                Menu("Reorder folder") {
                    ForEach(otherFolders, id: \.id) { folder in
                        Button("Before \(folder.title)") { reorder(before: folder.id.rawValue) }
                    }
                    Button("Move to end") { reorder(before: nil) }
                }
                // Its workspaces move to the top level, so nothing running is stopped.
                Button("Delete folder", role: .destructive) {
                    let id = folderID
                    Task { await edit(dismisses: true) { try $0.removeFolder(id) } }
                }
            }
            .disabled(folder == nil || isSubmitting)
            .navigationTitle("Folder actions")
            .toolbar { Button("Done") { dismiss() }.disabled(isSubmitting) }
            .interactiveDismissDisabled(isSubmitting)
            .onAppear {
                title = folder?.title ?? ""
                color = folder?.color.rawValue ?? WorkspaceColor.blue.rawValue
            }
        }
    }

    private var folder: RemoteFolderProjection? {
        scene.projection?.folders.first { $0.id.rawValue == folderID }
    }

    private var otherFolders: [RemoteFolderProjection] {
        scene.projection?.folders.filter { $0.id.rawValue != folderID } ?? []
    }

    private func reorder(before target: UUID?) {
        let id = folderID
        Task { await edit { try $0.reorderFolder(id, before: target) } }
    }

    private func edit(dismisses: Bool = false,
                      _ change: @escaping @Sendable (inout AccountLayout) throws -> Void) async {
        guard !isSubmitting else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        actionError = nil
        do {
            guard let account = scene.account else { throw AccountModelError.notConnected }
            try await account.edit(change)
            if dismisses { dismiss() }
        } catch { actionError = error.localizedDescription }
    }
}
