import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct SceneRootView: View {
    let services: CompanionServices
    @State private var scene = SceneModel(inboxMarks: .saved)
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @SceneStorage("workspaceSidebarCollapsed") private var workspaceSidebarCollapsed = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        content
            .accessibilityValue(horizontalSizeClass == .regular ? "regular" : "compact")
            .sheet(item: $scene.sheet) { sheet in
                switch sheet {
                case .settings:
                    NavigationStack {
                        CompanionSettingsView(services: services, scene: scene)
                    }
                case .workspaceActions(let workspaceID):
                    WorkspaceActionsView(scene: scene, workspaceID: workspaceID)
                case .folderActions(let folderID):
                    FolderActionsView(scene: scene, folderID: folderID)
                case .terminalActions(let route):
                    TerminalActionsView(scene: scene, route: route)
                case .terminalImageUpload(let route):
                    TerminalImageUploadSheet(scene: scene, route: route)
                case .terminalComposer(let route):
                    TerminalComposerView(scene: scene, route: route, draft: scene.composerDraft(for: route))
                case .serverFile(let request):
                    ServerFileView(scene: scene, request: request)
                }
            }
            .alert("MyTerm", isPresented: Binding(
                get: {
                    scene.errorMessage != nil || services.errorMessage != nil
                        || services.account?.errorMessage != nil
                },
                set: {
                    guard !$0 else { return }
                    scene.errorMessage = nil
                    services.errorMessage = nil
                    services.account?.errorMessage = nil
                }
            )) {
                Button("OK", role: .cancel) {
                    scene.errorMessage = nil
                    services.errorMessage = nil
                    services.account?.errorMessage = nil
                }
            } message: {
                Text(scene.errorMessage ?? services.errorMessage ?? services.account?.errorMessage ?? "Unknown error")
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: Task { await scene.sceneDidBecomeActive() }
                case .background: Task { await scene.sceneDidEnterBackground() }
                default: break
                }
            }
            .task(id: services.account.map(ObjectIdentifier.init)) {
                if scene.account !== services.account {
                    scene.reset()
                    scene.account = services.account
                    preferredCompactColumn = .sidebar
                }
                await scene.setSceneActive(scenePhase != .background)
            }
            .onChange(of: scene.projection) { _, _ in scene.layoutDidChange() }
            .onChange(of: scene.path) { _, path in
                if !path.isEmpty { preferredCompactColumn = .detail }
            }
    }

    @ViewBuilder
    private var content: some View {
        if services.isLoading {
            ProgressView("Loading your account")
        } else if services.account == nil {
            SignInView(services: services)
        } else {
            NavigationSplitView(columnVisibility: columnVisibility,
                                preferredCompactColumn: $preferredCompactColumn) {
                WorkspaceColumn(scene: scene, revealWorkspace: { preferredCompactColumn = .detail })
            } detail: {
                DetailColumn(scene: scene)
            }
            .navigationSplitViewStyle(.balanced)
        }
    }

    /// Remembers a collapsed workspace sidebar on regular widths. A compact layout
    /// drives visibility to `.detailOnly` as part of ordinary push navigation, and treating that as
    /// the user collapsing the column would hide it on the next launch on a wide screen.
    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: {
                guard horizontalSizeClass == .regular else { return .automatic }
                return workspaceSidebarCollapsed ? .detailOnly : .all
            },
            set: { visibility in
                guard horizontalSizeClass == .regular, visibility != .automatic else { return }
                workspaceSidebarCollapsed = visibility == .detailOnly
            }
        )
    }
}

private struct WorkspaceColumn: View {
    let scene: SceneModel
    let revealWorkspace: () -> Void
    @State private var isCreating = false
    @State private var newWorkspace: NewTabRequest?
    /// Recent is a view of its own; the workspaces are what the app opens on.
    @AppStorage("showsRecentTabs") private var showsRecent = false
    @State private var showsQuickJump = false
    @State private var collapsedFolders: Set<WorkspaceFolderID> = []
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var lastWorkspaceKey: String { "lastWorkspace-\(scene.account?.accountID.uuidString ?? "")" }

    var body: some View {
        @Bindable var scene = scene
        Group {
            if let account = scene.account, let projection = scene.projection, !projection.workspaces.isEmpty {
                if showsRecent {
                    CompanionSessionNavigationView(scene: scene, inbox: true, didOpen: revealWorkspace)
                } else {
                    workspaceList(account: account, projection: projection)
                }
            } else {
                emptyState
            }
        }
        .navigationTitle("Workspaces")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if scene.projection != nil, let notice = scene.account?.status.notice {
                Label(notice, systemImage: "network.slash")
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .accessibilityIdentifier("workspace-list-reconnecting")
            }
        }
        .serverChooser($newWorkspace, account: scene.account) { request, serverID in
            Task { await createWorkspace(folderID: request.newWorkspace?.folderID, on: serverID) }
        }
        .sheet(isPresented: $showsQuickJump) {
            NavigationStack {
                CompanionSessionNavigationView(scene: scene, inbox: false) {
                    showsQuickJump = false
                    revealWorkspace()
                }
                    .navigationTitle("Jump to a tab")
                    .toolbar { Button("Done") { showsQuickJump = false } }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Jump to a tab", systemImage: "magnifyingglass") { showsQuickJump = true }
                    .keyboardShortcut("p", modifiers: .command)
                Menu("Add folder or workspace", systemImage: "plus") {
                    Button("Add workspace", systemImage: "terminal") { requestWorkspace() }
                    Button("Add folder", systemImage: "folder.badge.plus") { Task { await createFolder() } }
                }
                .disabled(isCreating || scene.projection == nil)
            }
            // On the bottom bar, so that an iPad sidebar has room for its title.
            ToolbarItem(placement: .bottomBar) {
                Button(showsRecent ? "Show workspaces" : "Show recent",
                       systemImage: showsRecent ? "rectangle.grid.1x2" : "clock") {
                    showsRecent.toggle()
                }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Settings", systemImage: "gear") { scene.sheet = .settings }
                    .accessibilityIdentifier("open-settings")
            }
        }
        .onChange(of: scene.selectedWorkspaceID) { _, workspaceID in
            guard let workspaceID else { return }
            UserDefaults.standard.set(workspaceID.uuidString, forKey: lastWorkspaceKey)
        }
        .task(id: WorkspaceChoice(workspaceIDs: scene.projection?.workspaces.map(\.id.rawValue) ?? [],
                                  sizeClass: horizontalSizeClass)) {
            selectAWorkspace()
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let account = scene.account, scene.projection != nil || account.status == .empty {
            ContentUnavailableView {
                Label("No workspaces yet", systemImage: "rectangle.stack")
            } description: {
                Text(account.servers.isEmpty ? AccountWording.addAServer : "Add a workspace to get started.")
            } actions: {
                if !account.servers.isEmpty, scene.projection != nil {
                    Button("Add workspace") { requestWorkspace() }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else {
            ContentUnavailableView {
                Label("Loading workspaces", systemImage: "rectangle.stack")
            } description: {
                Text(scene.account?.status.notice ?? "Reading your account's workspaces.")
            }
        }
    }

    private func workspaceList(account: AccountModel, projection: RemoteWorkspaceProjection) -> some View {
        @Bindable var scene = scene
        let workspacesByFolder = Dictionary(grouping: projection.workspaces, by: \.folderID)
        return List(selection: $scene.selectedWorkspaceID) {
            ForEach(projection.folders, id: \.id) { folder in
                let folderWorkspaces = workspacesByFolder[folder.id, default: []]
                let isExpanded = !collapsedFolders.contains(folder.id)
                Section {
                    if isExpanded {
                        workspaceRows(folderWorkspaces)
                    }
                } header: {
                    folderHeader(folder, count: folderWorkspaces.count, isExpanded: isExpanded)
                        .listRowInsets(.leading, 16)
                }
                .listSectionMargins(.leading, 0)
            }
            Section {
                workspaceRows(workspacesByFolder[nil, default: []])
            }
            .listSectionMargins(.leading, 0)
        }
    }

    private struct WorkspaceChoice: Equatable {
        let workspaceIDs: [UUID]
        let sizeClass: UserInterfaceSizeClass?
    }

    /// Fills an empty detail column where the layout keeps the workspaces beside it, and repairs a
    /// selection closed elsewhere. A narrow layout stops at the workspace list.
    private func selectAWorkspace() {
        guard let workspaces = scene.projection?.workspaces else { return }
        let chosen = WorkspaceAutoSelection.choice(
            workspaces: workspaces,
            current: scene.selectedWorkspaceID,
            remembered: UserDefaults.standard.string(forKey: lastWorkspaceKey).flatMap(UUID.init(uuidString:)),
            opensWithoutAsking: horizontalSizeClass == .regular
        )
        guard chosen != scene.selectedWorkspaceID else { return }
        scene.selectedWorkspaceID = chosen
    }

    /// Asks for the server first when there is more than one.
    private func requestWorkspace(folderID: WorkspaceFolderID? = nil) {
        guard scene.account?.servers.isEmpty == false else {
            Task { await createWorkspace(folderID: folderID) }
            return
        }
        newWorkspace = NewTabRequest(kind: .terminal, groupID: TabGroupID(rawValue: UUID()),
                                     workspaceID: WorkspaceID(rawValue: UUID()),
                                     newWorkspace: NewTabRequest.NewWorkspace(folderID: folderID))
    }

    private func createWorkspace(folderID: WorkspaceFolderID?, on serverID: String? = nil) async {
        guard !isCreating else { return }
        isCreating = true
        defer { isCreating = false }
        do {
            let created = try await scene.createWorkspace(folderID: folderID, on: serverID)
            if let folderID { collapsedFolders.remove(folderID) }
            scene.navigateToWorkspace(created.rawValue)
            revealWorkspace()
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private func createFolder() async {
        do { try await scene.createFolder() }
        catch { scene.errorMessage = error.localizedDescription }
    }

    private func folderHeader(_ folder: RemoteFolderProjection, count: Int, isExpanded: Bool) -> some View {
        HStack {
            Button {
                if isExpanded {
                    collapsedFolders.insert(folder.id)
                } else {
                    collapsedFolders.remove(folder.id)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: "folder.fill")
                        .foregroundStyle(folder.color.indicatorColor)
                    Text(folder.title)
                        .foregroundStyle(.primary)
                    Text(count, format: .number)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folder.title)
            .accessibilityValue(isExpanded ? "Expanded, \(count) workspaces" : "Collapsed, \(count) workspaces")
            .accessibilityIdentifier("workspace-folder-\(folder.id.rawValue)")

            Button {
                requestWorkspace(folderID: folder.id)
            } label: {
                Label("Add workspace in \(folder.title)", systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .disabled(isCreating)
            Button {
                scene.sheet = .folderActions(folder.id.rawValue)
            } label: {
                Label("Manage \(folder.title)", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
        }
        .textCase(nil)
    }

    private func workspaceRows(_ workspaces: [RemoteWorkspaceItem]) -> some View {
        let ordered = workspaces.filter(\.isPinned) + workspaces.filter { !$0.isPinned }
        return ForEach(ordered, id: \.id) { workspace in
            NavigationLink(value: workspace.id.rawValue) {
                CompanionWorkspaceRow(workspace: workspace)
            }
            .listRowInsets(.leading, workspace.folderID == nil ? 16 : 28)
            .contextMenu {
                Button("Manage workspace") { scene.sheet = .workspaceActions(workspace.id.rawValue) }
            }
        }
    }
}

private struct CompanionWorkspaceRow: View {
    let workspace: RemoteWorkspaceItem
    @ScaledMetric(relativeTo: .body) private var iconWidth = 24.0

    private var activity: AgentActivity? {
        AgentActivity.mostUrgent(of: workspace.groups.lazy.flatMap(\.tabs).compactMap(\.agentActivity))
    }

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let emoji = workspace.emoji, !emoji.isEmpty {
                    Text(emoji)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                } else {
                    Image(systemName: "terminal")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: iconWidth)
            Text(workspace.title)
                .lineLimit(1)
            if workspace.isPinned {
                Image(systemName: "pin.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            if let activity {
                AgentChefBadge(state: activity, side: 18)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue([workspace.isPinned ? "Pinned" : nil, activity?.attentionDescription]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("workspace-\(workspace.id.rawValue)")
        .background {
            if let color = workspace.color {
                RoundedRectangle(cornerRadius: 8)
                    .fill(color.indicatorColor.opacity(0.18))
                    .padding(.horizontal, -6)
                    .padding(.vertical, -4)
            }
        }
    }
}

struct DetailColumn: View {
    let scene: SceneModel

    var body: some View {
        @Bindable var scene = scene
        NavigationStack(path: $scene.path) {
            WorkspaceDetail(scene: scene)
                .navigationDestination(for: CompanionRoute.self) { route in
                    switch route {
                    // Opening another session replaces the pushed route in place, and SwiftUI can
                    // keep the same TerminalScreen for it. A new identity per session re-runs the
                    // attach and lets the old screen's onDisappear detach the session it showed.
                    case .terminal(let route): TerminalScreen(scene: scene, route: route).id(route.id)
                    case .browser(let route): BrowserMetadataView(scene: scene, route: route)
                    case .conversation(let route): ConversationScreen(scene: scene, route: route)
                    }
                }
        }
        .onChange(of: scene.selectedWorkspaceID) { _, id in
            guard let id else { return }
            scene.navigateToWorkspace(id)
        }
    }
}
