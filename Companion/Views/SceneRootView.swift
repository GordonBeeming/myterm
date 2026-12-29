import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct SceneRootView: View {
    let services: CompanionServices
    @State private var scene = SceneModel()
    @State private var hasOfferedAutoSelect = false
    @State private var nativeAccount: NativeCompanionAccount?
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @SceneStorage("workspaceSidebarCollapsed") private var workspaceSidebarCollapsed = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        shell
            .accessibilityIdentifier("host-picker")
            .accessibilityValue(horizontalSizeClass == .regular ? "regular" : "compact")
            .sheet(item: $scene.sheet) { sheet in
                switch sheet {
                case .settings:
                    NavigationStack {
                        CompanionSettingsView(services: services, scene: scene)
                    }
                case .addHost:
                    AddHostView(services: services)
                case .hostActions(let connectionID):
                    HostActionsView(services: services, scene: scene, connectionID: connectionID)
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
                }
            }
            .alert("MyTerm", isPresented: Binding(
                get: { scene.errorMessage != nil || services.errorMessage != nil },
                set: { if !$0 { scene.errorMessage = nil; services.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {
                    scene.errorMessage = nil
                    services.errorMessage = nil
                }
            } message: {
                Text(scene.errorMessage ?? services.errorMessage ?? "Unknown error")
            }
            .task {
                // Ships on a slow timer rather than per event: the point is that a log is already
                // waiting on the Mac when something gets reported, not that it streams live.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(300))
                    guard UserDefaults.standard.bool(forKey: "collectDiagnostics"),
                          UserDefaults.standard.bool(forKey: "sendDiagnosticsToMac") else { continue }
                    await scene.uploadDiagnostics()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: Task { await scene.sceneDidBecomeActive(services: services) }
                case .background: Task { await scene.sceneDidEnterBackground(services: services) }
                default: break
                }
            }
            .task {
                await scene.setSceneActive(true, services: services)
                if !services.isLoading { consumePendingNotification() }
            }
            .task(id: services.isLoading) {
                if !services.isLoading { consumePendingNotification() }
            }
            .task(id: !services.isLoading && services.hasLoadedHostCatalog) {
                // A failed read is not an empty catalog. Wait for a successful load, including
                // one after a later pairing, before cleaning up profiles left by a removed Mac.
                if !services.isLoading, services.hasLoadedHostCatalog {
                    await scene.browserProfileStores.removeStoresForUnknownHosts(
                        keeping: Set(services.savedHosts.map(\.hostID)))
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .myTermNotificationRoute)) { _ in
                if !services.isLoading { consumePendingNotification() }
            }
            // Connection ownership stays at the scene root so changing the sidebar selection has
            // the same lifecycle in compact, expanded and multi-window layouts.
            .onChange(of: scene.selectedConnectionID) { _, connectionID in
                guard nativeAccount == nil else { return }
                preferredCompactColumn = .sidebar
                guard let connectionID,
                      let host = services.savedHosts.first(where: { $0.connectionID == connectionID }) else {
                    Task {
                        guard scene.selectedConnectionID == connectionID else { return }
                        await scene.disconnect()
                        offerAutoSelect()
                    }
                    return
                }
                if UITestConfiguration.showsWorkspaceSidebarFixture {
                    scene.projection = MachineUITestFixture.workspaceSidebar(for: host.hostID)
                    scene.connectionPhase = .online
                    return
                }
                Task {
                    guard scene.selectedConnectionID == connectionID else { return }
                    await scene.connect(to: host, services: services)
                }
            }
            .onChange(of: scene.path) { _, path in
                if !path.isEmpty { preferredCompactColumn = .detail }
            }
            .onChange(of: services.isLoading, initial: true) { _, _ in offerAutoSelect() }
            .onChange(of: services.hostStatuses) { _, _ in offerAutoSelect() }
            .onChange(of: services.savedHosts.map(\.connectionID)) { _, _ in offerAutoSelect() }
            .onChange(of: services.nativeAccounts) { _, accounts in
                guard let nativeAccount, !accounts.contains(nativeAccount) else { return }
                Task { await closeNativeAccount(nativeAccount) }
            }
    }

    @ViewBuilder
    private var shell: some View {
        if let nativeAccount {
            NavigationSplitView(columnVisibility: columnVisibility,
                                preferredCompactColumn: $preferredCompactColumn) {
                NativeServerSidebar(services: services, scene: scene, account: nativeAccount,
                                    returnToMachines: { await closeNativeAccount(nativeAccount) })
                    .id(nativeAccount.id)
            } detail: {
                DetailColumn(scene: scene, showsNativeSessions: true)
            }
            .navigationSplitViewStyle(.balanced)
        } else if scene.selectedConnectionID == nil {
            NavigationSplitView(columnVisibility: machineListColumnVisibility,
                                preferredCompactColumn: $preferredCompactColumn) {
                HostSidebar(services: services, scene: scene, openConnection: selectConnection) { account in
                    preferredCompactColumn = .sidebar
                    nativeAccount = account
                }
            } detail: {
                ContentUnavailableView("Choose a Mac", systemImage: "desktopcomputer")
            }
        } else {
            NavigationSplitView(columnVisibility: columnVisibility,
                                preferredCompactColumn: $preferredCompactColumn) {
                WorkspaceColumn(services: services, scene: scene, selectConnection: selectConnection,
                                revealWorkspace: { preferredCompactColumn = .detail })
            } detail: {
                DetailColumn(scene: scene)
            }
            .navigationSplitViewStyle(.balanced)
        }
    }

    private func closeNativeAccount(_ account: NativeCompanionAccount) async {
        guard nativeAccount == account else { return }
        await scene.disconnect()
        guard nativeAccount == account else { return }
        preferredCompactColumn = .sidebar
        nativeAccount = nil
        if !services.isLoading { consumePendingNotification() }
    }

    private func selectConnection(_ connectionID: SavedConnectionID) {
        scene.selectedConnectionID = connectionID
    }

    /// Before a Mac is chosen, the sidebar is the only useful navigation surface. Keep it visible
    /// beside the prompt on regular widths and let compact navigation show it as the root.
    private var machineListColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { horizontalSizeClass == .regular ? .all : .automatic },
            set: { _ in }
        )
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

    /// A single pairing needs no choice, including when another pairing was just removed.
    /// With several pairings, only offer the existing starred-Mac shortcut on initial entry.
    private func offerAutoSelect() {
        guard !services.isLoading, !services.savedHosts.isEmpty,
              services.nativeAccounts.isEmpty, nativeAccount == nil,
              !hasOfferedAutoSelect || services.savedHosts.count == 1,
              scene.selectedConnectionID == nil else { return }
        switch MachineAutoSelection.choice(hosts: services.savedHosts,
                                           statuses: services.hostStatuses,
                                           isStarred: services.isStarred) {
        case .waiting:
            return
        case .showTheList:
            hasOfferedAutoSelect = true
        case .select(let connectionID):
            hasOfferedAutoSelect = true
            selectConnection(connectionID)
        }
    }

    private func consumePendingNotification() {
        guard nativeAccount == nil, let destination = NotificationRouteBroker.shared.claim(),
              services.savedHosts.contains(where: { $0.connectionID == destination.connectionID }) else {
            return
        }
        scene.routeNotification(destination)
    }
}

private struct HostSidebar: View {
    let services: CompanionServices
    let scene: SceneModel
    let openConnection: (SavedConnectionID) -> Void
    let openNativeAccount: (NativeCompanionAccount) -> Void
    @State private var accountToRemove: NativeCompanionAccount?

    var body: some View {
        @Bindable var scene = scene
        List(selection: $scene.selectedConnectionID) {
            if services.isLoading {
                ProgressView("Loading Macs")
            } else if services.savedHosts.isEmpty && services.nativeAccounts.isEmpty {
                ContentUnavailableView {
                    Label("No paired Macs", systemImage: "desktopcomputer")
                } description: {
                    Text("Open MyTerm Settings → Companion on your Mac to get started.")
                } actions: {
                    Button("Add Mac") { scene.sheet = .addHost }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("add-mac")
                }
            } else {
                if !services.nativeAccounts.isEmpty {
                    Section("Personal accounts") {
                        ForEach(services.nativeAccounts) { account in
                            Button {
                                openNativeAccount(account)
                            } label: {
                                VStack(alignment: .leading) {
                                    Label("MyTerm servers", systemImage: "server.rack")
                                    Text(account.relay.url.host ?? account.relay.canonicalOrigin)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .accessibilityIdentifier("myterm-servers")
                            .contextMenu {
                                Button("Remove from this device", role: .destructive) { accountToRemove = account }
                            }
                        }
                    }
                }
                if !services.savedHosts.isEmpty {
                    MachineSections(services: services, scene: scene, openConnection: openConnection)
                }
            }
        }
        .navigationTitle("Macs")
        .toolbar { machineListToolbar(services: services, scene: scene) }
        .confirmationDialog("Remove this saved connection?", isPresented: Binding(
            get: { accountToRemove != nil },
            set: { if !$0 { accountToRemove = nil } }
        ), presenting: accountToRemove) { account in
            Button("Remove from this device", role: .destructive) {
                Task { await services.removeNativeAccount(account) }
            }
        }
    }
}

private struct NativeServerSidebar: View {
    let services: CompanionServices
    let scene: SceneModel
    let account: NativeCompanionAccount
    let returnToMachines: @MainActor () async -> Void

    @State private var servers: [NativeCompanionServer] = []
    @State private var selectedServer: NativeCompanionServer?
    @State private var sessions: [UUID] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var refreshID = UUID()
    @State private var sessionToOpen: UUID?

    var body: some View {
        List {
            if isLoading {
                ProgressView(selectedServer == nil ? "Finding MyTerm servers" : "Finding terminal sessions")
            } else if let errorMessage {
                ContentUnavailableView {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                } actions: {
                    Button("Retry") { refreshID = UUID() }
                }
            } else if selectedServer != nil {
                if let conversations = scene.conversationServer {
                    ServerConversationSection(scene: scene, server: conversations) { refreshID = UUID() }
                }
                if sessions.isEmpty {
                    ContentUnavailableView("No active terminal sessions", systemImage: "terminal")
                }
                ForEach(sessions, id: \.self) { sessionID in
                    Button {
                        sessionToOpen = sessionID
                    } label: {
                        VStack(alignment: .leading) {
                            Label("View session", systemImage: "terminal")
                            Text(sessionID.uuidString.lowercased())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(sessionToOpen != nil)
                    .accessibilityIdentifier("view-native-session-\(sessionID.uuidString.lowercased())")
                }
            } else {
                if servers.isEmpty {
                    ContentUnavailableView("No MyTerm servers with relay access", systemImage: "server.rack")
                }
                ForEach(servers) { server in
                    Button {
                        selectedServer = server
                        refreshID = UUID()
                    } label: {
                        VStack(alignment: .leading) {
                            Label(server.name, systemImage: "server.rack")
                            if scene.serversWaitingForPerson.contains(server.id) {
                                Text("Waiting for you")
                                    .font(.caption)
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(selectedServer?.name ?? "MyTerm servers")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(selectedServer == nil ? "Accounts and Macs" : "MyTerm servers",
                       systemImage: "chevron.left") {
                    Task {
                        if selectedServer == nil {
                            await returnToMachines()
                        } else {
                            await scene.disconnect()
                            selectedServer = nil
                            refreshID = UUID()
                        }
                    }
                }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Settings", systemImage: "gear") { scene.sheet = .settings }
                    .accessibilityIdentifier("open-server-settings")
            }
            if scene.path.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button("Refresh", systemImage: "arrow.clockwise") { refreshID = UUID() }
                        .disabled(isLoading || sessionToOpen != nil)
                }
            }
        }
        .task(id: refreshID) { await load() }
        .task(id: sessionToOpen) {
            guard let sessionID = sessionToOpen, let server = selectedServer else { return }
            defer { if sessionToOpen == sessionID { sessionToOpen = nil } }
            do {
                // A support check holds the relay connection, and a terminal never waits for it.
                await scene.conversationServer?.stopChecking()
                let serverID = try CloudflareCompanionTransport.connectionID(for: server.id)
                let connection = SavedConnectionID(relayOrigin: account.relay.canonicalOrigin,
                                                   accountID: account.accountID, hostID: serverID)
                // This route comes from server inventory. It carries no account layout metadata.
                let route = TerminalRoute(connectionID: connection, workspaceID: serverID,
                                          groupID: serverID, tabID: sessionID, sessionID: sessionID,
                                          title: "Terminal session")
                try await scene.selectNativeRelay(route, serverEndpointID: server.id,
                                                  discoverTransport: discovery(of: server.id))
            } catch is CancellationError {
                return
            } catch {
                errorMessage = "This terminal is unavailable."
            }
        }
    }

    private func discovery(
        of serverID: String
    ) -> @MainActor @Sendable () async throws -> CloudflareRelayTerminal {
        { [services, account] in
            let servers = try await services.discoverNativeServers(for: account)
            guard let current = servers.first(where: { $0.id == serverID }) else {
                throw RemoteError.wrongPeer
            }
            return current.transport
        }
    }

    private func load() async {
        guard scene.path.isEmpty else { return }
        let generation = refreshID
        let serverID = selectedServer?.id
        isLoading = true
        errorMessage = nil
        defer { if generation == refreshID { isLoading = false } }
        do {
            // A support check still running holds the relay connection.
            await scene.conversationServer?.stopChecking()
            let current = try await services.discoverNativeServers(for: account)
            try Task.checkCancellation()
            guard generation == refreshID else { return }
            if let serverID {
                guard let server = current.first(where: { $0.id == serverID }) else {
                    throw RemoteError.wrongPeer
                }
                await scene.closeNativeTerminalForInventory()
                guard scene.path.isEmpty, generation == refreshID else { return }
                let liveSessions = try await scene.withNativeOwner(
                    server.transport, serverEndpointID: server.id
                ) { try await $0.sessions() }
                try Task.checkCancellation()
                guard generation == refreshID else { return }
                sessions = liveSessions
                isLoading = false
                // After the terminals, so they are never held back by a server without conversations.
                await scene.prepareConversations(serverID: server.id, name: server.name,
                                                 discoverTransport: discovery(of: server.id))
            } else {
                servers = current
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == refreshID else { return }
            switch error as? RemoteError {
            case .wrongPeer, .authenticationRequired, .authenticationRevoked:
                errorMessage = "Check this device’s approval and the MyTerm server’s relay access."
            default:
                errorMessage = serverID == nil ? "MyTerm servers are unavailable." : "This MyTerm server is unavailable."
            }
        }
    }
}

/// The starred and unstarred sections in the initial Mac chooser.
private struct MachineSections: View {
    let services: CompanionServices
    let scene: SceneModel
    let openConnection: (SavedConnectionID) -> Void

    var body: some View {
        let starred = services.savedHosts.filter { services.isStarred($0.connectionID) }
        let rest = services.savedHosts.filter { !services.isStarred($0.connectionID) }
        if starred.isEmpty {
            rows(rest)
        } else {
            Section("Starred") { rows(starred) }
            if !rest.isEmpty { Section("All machines") { rows(rest) } }
        }
    }

    @ViewBuilder
    private func rows(_ hosts: [SavedHostDescriptor]) -> some View {
        ForEach(hosts, id: \.connectionID) { host in
            MachineRow(services: services, scene: scene, host: host) {
                openConnection(host.connectionID)
            }
                .tag(host.connectionID)
                .listRowBackground(
                    scene.selectedConnectionID == host.connectionID ? Color.accentColor.opacity(0.12) : nil
                )
                .contextMenu {
                    starButton(for: host)
                    Button("Manage Mac") { scene.sheet = .hostActions(host.connectionID) }
                }
                .swipeActions(edge: .leading) { starButton(for: host) }
        }
    }

    /// Offered three ways on purpose. The inline control is the one to reach for, but a pane
    /// switcher shipped unusable once because an overlay sat on top of it, so the context menu and
    /// the swipe are there to keep starring reachable if that happens again.
    private func starButton(for host: SavedHostDescriptor) -> some View {
        let starred = services.isStarred(host.connectionID)
        return Button(starred ? "Unstar" : "Star",
                      systemImage: starred ? "star.slash" : "star") {
            services.setStarred(!starred, for: host.connectionID)
        }
        .tint(.yellow)
    }
}

private struct MachineRow: View {
    let services: CompanionServices
    let scene: SceneModel
    let host: SavedHostDescriptor
    let openConnection: () -> Void

    var body: some View {
        let starred = services.isStarred(host.connectionID)
        let displayName = services.displayName(for: host)
        HStack(spacing: 12) {
            // The star must never be a child of this button. A Button inside a Button's label is
            // not hittable on iOS, which a UI test caught doing exactly that.
            Button(action: openConnection) {
                identity(displayName: displayName)
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            Button {
                services.setStarred(!starred, for: host.connectionID)
            } label: {
                Image(systemName: starred ? "star.fill" : "star")
                    .foregroundStyle(Color(uiColor: .label))
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            // Borderless keeps the tap on the star instead of the row it sits in.
            .buttonStyle(.borderless)
            .accessibilityLabel(starred ? "Unstar \(displayName)" : "Star \(displayName)")
            .accessibilityIdentifier("star-\(host.hostID.uuidString)-\(host.relay.canonicalOrigin)")
        }
    }

    private func identity(displayName: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.headline)
                    .foregroundStyle(Color(uiColor: .label))
                // Only worth a line when it differs: otherwise it repeats what is directly above.
                if displayName != host.name {
                    Text(host.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(host.relay.hostedRelay.map { "\($0.title) relay" }
                     ?? host.relay.url.host() ?? host.relay.canonicalOrigin)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Color(uiColor: .label).opacity(0.82))
                    .accessibilityLabel(host.relay.canonicalOrigin)
                if let phase {
                    Text(phase == .online ? "Reachable" : phase.title(deviceOffline: DeviceNetworkMonitor.shared.isOffline))
                        .foregroundStyle(Color(uiColor: .label).opacity(0.82))
                }
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
    }

    private var phase: ConnectionPhase? {
        scene.selectedConnectionID == host.connectionID
            ? scene.connectionPhase
            : services.hostStatuses[host.connectionID]
    }
}

@MainActor @ToolbarContentBuilder
private func machineListToolbar(services: CompanionServices, scene: SceneModel) -> some ToolbarContent {
    if !services.savedHosts.isEmpty || !services.nativeAccounts.isEmpty {
        ToolbarItem(placement: .primaryAction) {
            Button("Add Mac", systemImage: "plus") { scene.sheet = .addHost }
                .accessibilityIdentifier("add-mac")
        }
    }
    ToolbarItem(placement: .primaryAction) {
        Button("Refresh Macs", systemImage: "arrow.clockwise") {
            Task { await services.refreshHostStatuses() }
        }
    }
    ToolbarItem(placement: .bottomBar) {
        Button("Settings", systemImage: "gear") { scene.sheet = .settings }
            .accessibilityIdentifier("open-settings")
    }
}

private struct WorkspaceColumn: View {
    let services: CompanionServices
    let scene: SceneModel
    let selectConnection: (SavedConnectionID) -> Void
    let revealWorkspace: () -> Void
    @State private var isCreating = false
    @AppStorage("showsSessionInbox") private var showsSessionInbox = true
    @State private var showsQuickJump = false
    @State private var collapsedFolders: Set<WorkspaceFolderID> = []
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        @Bindable var scene = scene
        Group {
            if scene.selectedConnectionID == nil {
                ContentUnavailableView("Choose a Mac", systemImage: "desktopcomputer")
            } else if scene.projection == nil {
                // Only when there is nothing to show. Checking the phase first put this over a
                // list that had been deliberately kept, so the column still emptied on every
                // reconnect and there was nothing to move to.
                ContentUnavailableView(connectionTitle,
                                       systemImage: "network.slash",
                                       description: Text(connectionDescription))
            } else if showsSessionInbox {
                CompanionSessionNavigationView(scene: scene, inbox: true, didOpen: revealWorkspace)
            } else if let projection = scene.projection {
                let workspacesByFolder = Dictionary(grouping: projection.workspaces, by: \.folderID)
                List(selection: $scene.selectedWorkspaceID) {
                    if scene.connectionPhase != .online {
                        // The list is the one this Mac last sent, so say so rather than letting it
                        // read as live. Tapping a workspace is still the point of keeping it.
                        Section {
                            Label(connectionTitle, systemImage: "network.slash")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("workspace-list-reconnecting")
                                .listRowInsets(.leading, 16)
                        }
                        .listSectionMargins(.leading, 0)
                    }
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
            } else {
                ProgressView("Loading workspaces")
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .top, spacing: 0) {
            if let host = selectedHost {
                serverMenu(for: host)
                    .background(.bar)
            }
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
                Button(showsSessionInbox ? "Show workspaces" : "Show inbox",
                       systemImage: showsSessionInbox ? "rectangle.grid.1x2" : "tray") {
                    showsSessionInbox.toggle()
                }
                Button("Jump to a tab", systemImage: "magnifyingglass") { showsQuickJump = true }
                    .keyboardShortcut("p", modifiers: .command)
                if scene.connectionPhase == .online {
                    Menu("Add folder or workspace", systemImage: "plus") {
                        Button("Add workspace", systemImage: "terminal") { Task { await create(workspace: true) } }
                        Button("Add folder", systemImage: "folder.badge.plus") { Task { await create(workspace: false) } }
                    }
                    .disabled(isCreating)
                }
            }
            ToolbarItem(placement: .bottomBar) {
                Button("Settings", systemImage: "gear") { scene.sheet = .settings }
                    .accessibilityIdentifier("open-connected-settings")
            }
        }
        .onChange(of: scene.selectedConnectionID) { _, _ in
            collapsedFolders.removeAll()
        }
        .onChange(of: scene.selectedWorkspaceID) { _, workspaceID in
            // Only a real choice is remembered. Switching Macs sets the new connection before
            // `connect` clears the workspace, so persisting the nil would wipe the destination
            // Mac's memory moments before it is read back.
            guard let connectionID = scene.selectedConnectionID, let workspaceID else { return }
            services.setLastWorkspaceID(workspaceID, for: connectionID)
        }
        .task(id: WorkspaceChoice(connectionID: scene.selectedConnectionID,
                                  workspaceIDs: scene.projection?.workspaces.map(\.id.rawValue) ?? [],
                                  sizeClass: horizontalSizeClass)) {
            selectAWorkspace()
        }
    }

    /// The workspaces on offer for one Mac, and whether the layout has room to show one beside
    /// them. Re-running the choice on any change means a workspace deleted on the Mac is replaced
    /// rather than left selected, and an iPad widened out of Split View fills its detail column.
    private struct WorkspaceChoice: Equatable {
        let connectionID: SavedConnectionID?
        let workspaceIDs: [UUID]
        let sizeClass: UserInterfaceSizeClass?
    }

    /// Fills an empty detail column where the layout keeps the Macs and workspaces beside it, and
    /// repairs a selection the Mac has closed anywhere.
    ///
    /// A narrow layout stops at the workspace list: there, selecting a workspace is a push into
    /// its terminal with the lists left behind, so opening on one gives no sign of which Mac or
    /// workspace you are in. Choosing is left to the person.
    private func selectAWorkspace() {
        guard let connectionID = scene.selectedConnectionID,
              let workspaces = scene.projection?.workspaces else { return }
        let chosen = WorkspaceAutoSelection.choice(
            workspaces: workspaces,
            current: scene.selectedWorkspaceID,
            remembered: services.preference(for: connectionID).lastWorkspaceID,
            opensWithoutAsking: horizontalSizeClass == .regular
        )
        guard chosen != scene.selectedWorkspaceID else { return }
        scene.selectedWorkspaceID = chosen
    }

    private var selectedHost: SavedHostDescriptor? {
        services.savedHosts.first { $0.connectionID == scene.selectedConnectionID }
    }

    private func serverMenu(for selectedHost: SavedHostDescriptor) -> some View {
        let hosts = services.savedHosts
        let names = Dictionary(grouping: hosts, by: services.displayName(for:))
        let displayName = services.displayName(for: selectedHost)
        return Menu {
            if hosts.count > 1 {
                Section("Switch server") {
                    ForEach(hosts, id: \.connectionID) { host in
                        let name = services.displayName(for: host)
                        let title = host.serverPickerTitle(displayName: name, matching: names[name, default: []])
                        Button {
                            selectConnection(host.connectionID)
                        } label: {
                            if host.connectionID == selectedHost.connectionID {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            }
            if !services.nativeAccounts.isEmpty {
                Button("Accounts and Macs", systemImage: "list.bullet") {
                    scene.selectedConnectionID = nil
                }
            }
            Section {
                let starred = services.isStarred(selectedHost.connectionID)
                Button(starred ? "Unstar" : "Star", systemImage: starred ? "star.slash" : "star") {
                    services.setStarred(!starred, for: selectedHost.connectionID)
                }
                Button("Manage Mac", systemImage: "desktopcomputer") {
                    scene.sheet = .hostActions(selectedHost.connectionID)
                }
                Button("Add Mac", systemImage: "plus") { scene.sheet = .addHost }
                Button("Refresh Macs", systemImage: "arrow.clockwise") {
                    Task { await services.refreshHostStatuses() }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(displayName).lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
            }
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 16)
            .contentShape(.rect)
        }
        .accessibilityLabel("Server, \(displayName)")
        .accessibilityIdentifier("server-picker")
    }

    private func create(workspace: Bool, folderID: WorkspaceFolderID? = nil) async {
        guard !isCreating, let hostID = scene.selectedHostID,
              let connectionID = scene.selectedConnectionID else { return }
        let sourceWorkspaceID = scene.selectedWorkspaceID
        isCreating = true
        defer { isCreating = false }
        do {
            let operation: CommandOperation = workspace ? .workspaceCreate : .folderCreate
            let payload = workspace
                ? try JSONEncoder().encode(RemoteWorkspaceCreatePayload(folderID: folderID))
                : try JSONEncoder().encode(RemoteFolderCreatePayload())
            let result = try await scene.command(operation, metadata: MessageMetadata(
                hostID: hostID, workspaceID: workspace ? sourceWorkspaceID : nil
            ), payload: payload)
            guard scene.selectedConnectionID == connectionID,
                  scene.selectedWorkspaceID == sourceWorkspaceID else { return }
            if workspace, let result {
                let created = try JSONDecoder().decode(RemoteIdentifierResult.self, from: result)
                if let folderID { collapsedFolders.remove(folderID) }
                scene.navigateToWorkspace(created.id)
                // Inbox rows use explicit destinations rather than List(selection:), so changing
                // the selected workspace alone cannot advance a collapsed split view. Creation
                // must reveal its existing detail column, without pushing a second detail page.
                revealWorkspace()
            }
        } catch { scene.errorMessage = error.localizedDescription }
    }

    private var connectionTitle: String {
        scene.connectionPhase.title(deviceOffline: DeviceNetworkMonitor.shared.isOffline)
    }

    private var connectionDescription: String {
        if DeviceNetworkMonitor.shared.isOffline && scene.connectionPhase != .online {
            return "This \(UIDevice.current.model) is not connected to the internet."
        }
        return switch scene.connectionPhase {
        case .failed(let value): value
        case .disconnected: "The Mac is offline or MyTerm is not running."
        default: "Waiting for an encrypted response from the paired Mac."
        }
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
                Task { await create(workspace: true, folderID: folder.id) }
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
    var showsNativeSessions = false

    var body: some View {
        @Bindable var scene = scene
        NavigationStack(path: $scene.path) {
            Group {
                if showsNativeSessions {
                    ContentUnavailableView("Choose a session", systemImage: "terminal")
                } else {
                    WorkspaceDetail(scene: scene)
                }
            }
                .navigationDestination(for: CompanionRoute.self) { route in
                    switch route {
                    // Opening another session replaces the pushed route in place, and SwiftUI can
                    // keep the same TerminalScreen for it. Its attach task is keyed on the
                    // connection, not the route, so the new session was never attached and the pane
                    // stayed on "Attaching terminal". A new identity per session re-runs the attach
                    // and lets the old screen's onDisappear detach the session it showed.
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
