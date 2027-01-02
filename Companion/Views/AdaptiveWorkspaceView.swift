import MyTermCore
import MyTermRemote
import SwiftUI

enum WorkspacePresentationStyle: String, CaseIterable {
    case adaptive, terminalList

    var title: String {
        switch self {
        case .adaptive: "Adaptive panes"
        case .terminalList: "Terminal list"
        }
    }
}

private struct WorkspaceVisibilityRequest: Hashable {
    let ownerID: UUID?
    let routes: [TerminalRoute]
}

struct AdaptiveWorkspaceView: View {
    let scene: SceneModel
    let workspace: RemoteWorkspaceItem
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.self) private var environment
    @AppStorage("showTerminalKeys") private var showTerminalKeys = false
    /// The maximised pane only; which pane and tab were last looked at is scene state.
    private let paneSelections = PaneSelectionStore()
    @ScaledMetric(relativeTo: .caption) private var tabLabelWidth: CGFloat = 120
    @State private var visibilityOwnerID: UUID?
    @State private var selectedTabs: [TabGroupID: TabID] = [:]
    /// The tab picked in this view, which a widening layout keeps.
    @State private var tabChosenHere: TabID?
    @State private var reportedTab: UUID?
    @State private var focusedGroupID: TabGroupID?
    @State private var maximizedGroupID: TabGroupID?
    @State private var showsTabOverview = false
    @State private var newTab: NewTabRequest?
    @State private var hasShownCompact = false

    init(scene: SceneModel, workspace: RemoteWorkspaceItem) {
        self.scene = scene
        self.workspace = workspace
    }

    private var usesWideLayout: Bool { horizontalSizeClass == .regular && workspace.layout != nil }
    private var usesVerticalToolbar: Bool { environment.usesVerticalToolbar }
    private var validMaximizedGroupID: TabGroupID? {
        guard let id = maximizedGroupID,
              workspace.groups.contains(where: { $0.id == id }),
              workspace.layout.map(groupIDs(in:))?.contains(id) == true else { return nil }
        return id
    }
    private var focusedGroup: RemoteTabGroupProjection? {
        workspace.groups.first { $0.id == (validMaximizedGroupID ?? focusedGroupID) }
            ?? workspace.groups.first { $0.id == workspace.focusedGroupID }
            ?? workspace.groups.first
    }
    private var resolvedCompactSelection: (RemoteTabGroupProjection, RemoteTabProjection)? {
        scene.resolvedPaneSelection(in: workspace)
    }
    private var compactOnScreen: PaneSelection? {
        guard !usesWideLayout, let (group, tab) = resolvedCompactSelection else { return nil }
        return PaneSelection(groupID: group.id, tabID: tab.id)
    }
    private var toolbarSelection: (RemoteTabGroupProjection, RemoteTabProjection)? {
        guard usesWideLayout else { return resolvedCompactSelection }
        guard let group = focusedGroup, let tab = selectedTab(in: group) else { return nil }
        return (group, tab)
    }
    private var visibleRoutes: [TerminalRoute] {
        if usesWideLayout {
            let visibleGroups = Set(validMaximizedGroupID.map { [$0] } ?? workspace.layout.map(groupIDs(in:)) ?? [])
            return workspace.groups.filter { visibleGroups.contains($0.id) }.compactMap { group in
                selectedTab(in: group).flatMap { route(for: $0, group: group) }
            }
        }
        guard let (group, tab) = resolvedCompactSelection,
              let route = route(for: tab, group: group) else { return [] }
        return [route]
    }

    var body: some View {
        let visibility = WorkspaceVisibilityRequest(ownerID: visibilityOwnerID,
                                                    routes: visibleRoutes)
        Group {
            if usesWideLayout, let layout = workspace.layout {
                if let id = validMaximizedGroupID {
                    groupPane(id)
                } else {
                    layoutView(layout)
                }
            } else if let (group, tab) = resolvedCompactSelection {
                // An inset rather than a stack, so the strip stays pinned under the navigation
                // bar and the terminal keeps every point below it.
                paneContent(tab, group: group, focused: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if !usesVerticalToolbar {
                            paneSwitcher(selectedGroup: group, selectedTab: tab)
                        }
                    }
            } else {
                ContentUnavailableView {
                    Label("No tabs", systemImage: "terminal")
                } description: {
                    Text("Create a terminal in this workspace.")
                } actions: {
                    if let group = workspace.groups.first {
                        Button("New terminal") {
                            newTab = NewTabRequest(kind: .terminal, groupID: group.id, workspaceID: workspace.id)
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("new-terminal")
                    }
                }
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 27.1, *), usesVerticalToolbar, !workspace.groups.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(workspacePickerTitle, systemImage: "rectangle.on.rectangle") {
                        showsTabOverview = true
                    }
                    .accessibilityIdentifier("workspace-terminal-picker")
                }
                .visibilityPriority(.high)
                if let (group, tab) = toolbarSelection, let route = route(for: tab, group: group),
                   let state = scene.terminalStates[route.id] {
                    ToolbarItem(placement: .primaryAction) {
                        TerminalControlBar(scene: scene, state: state).toolbarMenu
                    }
                }
            } else if !usesWideLayout, !workspace.groups.isEmpty {
                ToolbarItem(placement: .principal) {
                    Button {
                        showsTabOverview = true
                    } label: {
                        Label(workspace.title, systemImage: "rectangle.on.rectangle")
                            .labelStyle(.titleAndIcon)
                            .lineLimit(1)
                    }
                    .accessibilityHint("Opens the tab overview")
                    .accessibilityIdentifier("workspace-terminal-picker")
                }
            } else if !workspace.groups.isEmpty {
                ToolbarItem(placement: .primaryAction) {
                    Button(workspacePickerTitle, systemImage: "rectangle.on.rectangle") {
                        showsTabOverview = true
                    }
                    .accessibilityIdentifier("workspace-terminal-picker")
                }
            }
            if usesVerticalToolbar || !usesWideLayout,
               let (group, tab) = toolbarSelection, let route = route(for: tab, group: group) {
                ToolbarItem(placement: .primaryAction) {
                    Button("Terminal actions", systemImage: "ellipsis.circle") {
                        scene.sheet = .terminalActions(route)
                    }
                    .accessibilityIdentifier("workspace-terminal-actions")
                }
            }
            if usesWideLayout {
                ToolbarItem(placement: .primaryAction) {
                    Button(validMaximizedGroupID == nil ? "Maximise pane" : "Restore panes",
                           systemImage: validMaximizedGroupID == nil ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left") {
                        setMaximised(validMaximizedGroupID == nil ? focusedGroup?.id : nil)
                    }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .accessibilityIdentifier("toggle-maximise-pane")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                HideKeyboardButton()
                Button(showTerminalKeys ? "Hide terminal keys" : "Show terminal keys", systemImage: "command") {
                    showTerminalKeys.toggle()
                }
                .accessibilityIdentifier("toggle-terminal-keys")
            }
        }
        .sheet(isPresented: $showsTabOverview) {
            WorkspaceTabOverview(
                scene: scene, workspace: workspace, selection: toolbarSelection?.1.id,
                terminalRoute: route(for:group:),
                onSelect: selectTab(tab:group:),
                onCreate: createTab(kind:in:on:),
                onOpenConversation: { summary, serverID, group in
                    Task {
                        do {
                            let tabID = try await scene.openConversation(summary, on: serverID, in: group.id,
                                                                         of: workspace.id)
                            follow(tabID, in: group.id)
                        } catch { scene.errorMessage = error.localizedDescription }
                    }
                }
            )
        }
        .serverChooser($newTab, account: scene.account) { request, serverID in
            Task {
                do {
                    let tabID = try await scene.createTab(request.kind, in: request.groupID,
                                                          of: request.workspaceID, on: serverID)
                    follow(tabID, in: request.groupID)
                } catch { scene.errorMessage = error.localizedDescription }
            }
        }
        .onAppear {
            visibilityOwnerID = UUID()
            // Restored even when the pane it names is gone: `validMaximizedGroupID` renders that
            // as unmaximised, and the pane coming back should bring the layout back rather than
            // having quietly dropped it.
            if maximizedGroupID == nil,
               let remembered = paneSelections.maximizedGroupID(for: workspace.id) {
                maximizedGroupID = remembered
                // Focus follows it. A maximised pane is the only one on screen, and leaving focus
                // on another pane renders it as a bystander: no
                // keyboard, and the terminal keys hidden until it is tapped.
                if focusedGroupID == nil { focusedGroupID = remembered }
            }
        }
        .onChange(of: compactOnScreen, initial: true) { _, selection in
            guard let selection else { return }
            if !hasShownCompact {
                hasShownCompact = true
                // Read before it is saved below: a tab this device was left on is its own choice,
                // and the first tab of a workspace never opened here is not.
                if tabChosenHere == nil, scene.paneSelection(for: workspace.id)?.tabID == selection.tabID {
                    tabChosenHere = selection.tabID
                }
            }
            scene.rememberOnScreen(selection, in: workspace.id)
        }
        .onChange(of: toolbarSelection?.1.id, initial: true) { _, tabID in
            reportedTab = tabID?.rawValue
            scene.shownWorkspaceTab = reportedTab
        }
        .onChange(of: scene.requestedTab, initial: true) { _, requested in
            guard let requested, let tabID = requested.tabID,
                  workspace.groups.contains(where: { $0.id == requested.groupID }) else { return }
            scene.requestedTab = nil
            guard usesWideLayout else {
                tabChosenHere = tabID
                scene.selectPane(requested, for: workspace.id)
                return
            }
            focusedGroupID = requested.groupID
            selectedTabs[requested.groupID] = tabID
            if validMaximizedGroupID != nil { setMaximised(requested.groupID) }
        }
        .onChange(of: usesWideLayout) { _, isWide in
            if isWide, let (group, tab) = resolvedCompactSelection {
                focusedGroupID = group.id
                selectedTabs[group.id] = tabChosenHere == tab.id ? tab.id : nil
                if validMaximizedGroupID != nil { setMaximised(group.id) }
            } else if !isWide, focusedGroupID != nil, let group = focusedGroup {
                // Only what was focused on this device moves the saved choice. A pane the wide layout
                // was given by it, with no tab picked since, already has the right one saved.
                let picked = selectedTabs[group.id]
                let open = group.tabs.first { $0.id == picked }
                if open == nil, scene.paneSelection(for: workspace.id)?.groupID == group.id { return }
                // A picked tab closed since leaves the pane at its first one.
                select(group: group, tab: picked == nil ? selectedTab(in: group) : open)
            }
        }
        .task(id: visibility) {
            guard let owner = visibility.ownerID, !Task.isCancelled else { return }
            scene.configureVisibleWorkspaceTerminals(visibility.routes, ownerID: owner)
        }
        .onDisappear {
            if scene.shownWorkspaceTab == reportedTab { scene.shownWorkspaceTab = nil }
            visibilityOwnerID = nil
            guard let owner = visibility.ownerID else { return }
            scene.clearVisibleWorkspaceTerminals(ownerID: owner)
        }
    }

    /// Maximising is a view choice this device makes about this workspace, so it is stored the way
    /// the compact pane choice is — otherwise every return to the workspace rebuilds this view and
    /// drops back to the shared pane arrangement.
    private func setMaximised(_ groupID: TabGroupID?) {
        maximizedGroupID = groupID
        paneSelections.setMaximizedGroupID(groupID, for: workspace.id)
    }

    private func select(group: RemoteTabGroupProjection, tab: RemoteTabProjection?) {
        tabChosenHere = tab?.id
        scene.selectPane(PaneSelection(groupID: group.id, tabID: tab?.id), for: workspace.id)
    }

    private var workspacePickerTitle: String {
        guard let (_, tab) = toolbarSelection else { return "Switch panes and tabs" }
        return "Switch panes and tabs, \(tab.title)"
    }

    private func selectTab(tab: RemoteTabProjection, group: RemoteTabGroupProjection) {
        if usesWideLayout {
            focusedGroupID = group.id
            selectedTabs[group.id] = tab.id
            if validMaximizedGroupID != nil { setMaximised(group.id) }
        } else {
            select(group: group, tab: tab)
        }
    }

    /// The compact switcher: a row of panes, and a row of the selected pane's terminals when it
    /// holds more than one. Everything switches on a plain tap; nothing hides behind a long press.
    @ViewBuilder
    private func paneSwitcher(selectedGroup: RemoteTabGroupProjection,
                              selectedTab: RemoteTabProjection) -> some View {
        VStack(spacing: 0) {
            if workspace.groups.count > 1 {
                switcherStrip(identifier: "workspace-pane-switcher",
                              selectedID: selectedGroup.id.rawValue) {
                    ForEach(Array(workspace.groups.enumerated()), id: \.element.id) { index, group in
                        let isSelected = group.id == selectedGroup.id
                        paneChip(title: "Pane \(index + 1)",
                                 detail: (isSelected ? selectedTab
                                     : scene.paneTab(openingPane: group, in: workspace.id))?.title,
                                 isSelected: isSelected,
                                 identifier: "workspace-pane-chip-\(index)") {
                            select(group: group, tab: scene.paneTab(openingPane: group, in: workspace.id))
                        }
                        .id(group.id.rawValue)
                    }
                }
            }
            if selectedGroup.tabs.count > 1 {
                switcherStrip(identifier: "workspace-terminal-switcher",
                              selectedID: selectedTab.id.rawValue) {
                    ForEach(Array(selectedGroup.tabs.enumerated()), id: \.element.id) { index, tab in
                        paneChip(title: tab.title, detail: scene.paneServerLabel(forTab: tab.id),
                                 isSelected: tab.id == selectedTab.id,
                                 identifier: "workspace-terminal-chip-\(index)") {
                            select(group: selectedGroup, tab: tab)
                        }
                        .id(tab.id.rawValue)
                    }
                }
            }
        }
    }

    private func switcherStrip<Content: View>(identifier: String, selectedID: UUID,
                                              inPane: Bool = false,
                                              @ViewBuilder content: @escaping () -> Content) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: inPane ? 4 : 8) { content() }
                    .padding(.horizontal, inPane ? 4 : 12)
                    .padding(.vertical, inPane ? 0 : 6)
            }
            .scrollIndicators(.hidden)
            // Without this the top strip inherits the navigation bar's edge effect, whose overlay
            // covers the chips and swallows their taps.
            .scrollEdgeEffectHidden(true, for: .top)
            .onAppear { proxy.scrollTo(selectedID, anchor: .center) }
            .onChange(of: selectedID) { _, id in
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.bar)
        .accessibilityIdentifier(identifier)
    }

    private func paneChip(title: String, detail: String?, isSelected: Bool, identifier: String,
                          onSelect: @escaping () -> Void) -> some View {
        Button(action: onSelect) {
            HStack(spacing: 4) {
                Text(title)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .foregroundStyle(Color.primary)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12),
                        in: Capsule())
            .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectedTab(in group: RemoteTabGroupProjection) -> RemoteTabProjection? {
        group.tabs.first { $0.id == selectedTabs[group.id] }
            ?? group.tabs.first { $0.id == group.selectedTabID }
            ?? group.tabs.first
    }

    private func route(for tab: RemoteTabProjection, group: RemoteTabGroupProjection) -> TerminalRoute? {
        scene.terminalRoute(for: tab, groupID: group.id, workspaceID: workspace.id)
    }

    @ViewBuilder
    private func paneContent(_ tab: RemoteTabProjection, group: RemoteTabGroupProjection,
                             focused: Bool) -> some View {
        switch tab.kind {
        case .terminal:
            if let route = route(for: tab, group: group) {
                CompanionTerminalPane(scene: scene, route: route,
                                      showTerminalKeys: showTerminalKeys && focused,
                                      showsControlBar: !usesVerticalToolbar,
                                      requestsKeyboardFocus: focused && !showsTabOverview,
                                      onToggleMaximise: usesWideLayout ? {
                                          focusedGroupID = group.id
                                          setMaximised(maximizedGroupID == group.id ? nil : group.id)
                                      } : nil)
                    .id(route.id)
            } else {
                ContentUnavailableView("Terminal unavailable", systemImage: "terminal")
            }
        case .browser:
            if let route = scene.browserRoute(for: tab, groupID: group.id, workspaceID: workspace.id) {
                BrowserMetadataView(scene: scene, route: route, embedded: true)
            } else {
                ContentUnavailableView("Browser unavailable", systemImage: tab.kind.companionSymbol)
            }
        case .conversation:
            if let route = scene.conversationRoute(for: tab) {
                ConversationScreen(scene: scene, route: route, embedded: true)
                    .id(route.id)
            } else {
                ContentUnavailableView("Conversation unavailable", systemImage: tab.kind.companionSymbol)
            }
        }
    }

    private func groupPane(_ groupID: TabGroupID) -> some View {
        Group {
            if let group = workspace.groups.first(where: { $0.id == groupID }),
               let tab = selectedTab(in: group) {
                VStack(spacing: 0) {
                    if group.tabs.count > 1 || !usesVerticalToolbar {
                        paneHeader(group: group, tab: tab)
                    }
                    paneContent(tab, group: group, focused: focusedGroup?.id == groupID)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("workspace-pane")
                .overlay {
                    if focusedGroup?.id == groupID {
                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
                .simultaneousGesture(TapGesture().onEnded { focusedGroupID = groupID })
            } else {
                ContentUnavailableView("Pane unavailable", systemImage: "rectangle.slash")
            }
        }
    }

    private func paneHeader(group: RemoteTabGroupProjection, tab: RemoteTabProjection) -> some View {
        HStack {
            if group.tabs.count > 1 {
                switcherStrip(identifier: "workspace-pane-tabs", selectedID: tab.id.rawValue, inPane: true) {
                    ForEach(group.tabs, id: \.id) { item in
                        paneTab(item, in: group, selected: item.id == tab.id)
                            .id(item.id.rawValue)
                    }
                }
            } else {
                Button {
                    focusedGroupID = group.id
                    showsTabOverview = true
                } label: {
                    Label(tab.title, systemImage: tab.kind.companionSymbol)
                        .lineLimit(1)
                }
                .accessibilityIdentifier("pane-tab-picker")
                if let server = scene.paneServerLabel(forTab: tab.id) {
                    Text(server)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityLabel("On \(server)")
                        .accessibilityIdentifier("pane-server-label")
                }
                Spacer()
            }
            if !usesVerticalToolbar {
                Button(maximizedGroupID == group.id ? "Restore panes" : "Maximise pane",
                       systemImage: maximizedGroupID == group.id ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                    focusedGroupID = group.id
                    setMaximised(maximizedGroupID == group.id ? nil : group.id)
                }
                .labelStyle(.iconOnly)
                if let route = route(for: tab, group: group) {
                    Button("Terminal actions", systemImage: "ellipsis") {
                        scene.sheet = .terminalActions(route)
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .font(.caption)
        .padding(.horizontal, 6)
        .padding(.vertical, group.tabs.count > 1 ? 0 : 6)
        .background(.bar)
    }

    private func paneTab(_ tab: RemoteTabProjection, in group: RemoteTabGroupProjection,
                         selected: Bool) -> some View {
        Button {
            selectTab(tab: tab, group: group)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: tab.kind.companionSymbol)
                VStack(alignment: .leading, spacing: 0) {
                    Text(tab.title)
                        .fontWeight(selected ? .semibold : .regular)
                    if let server = scene.paneServerLabel(forTab: tab.id) {
                        Text(server)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("On \(server)")
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: tabLabelWidth, alignment: .leading)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .bottom) {
                if selected { Capsule().fill(Color.accentColor).frame(height: 2) }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("workspace-pane-tab-\(tab.id.rawValue)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func createTab(kind: RemoteTabKind, in group: RemoteTabGroupProjection,
                           on serverID: String) async throws {
        let tabID = try await scene.createTab(kind, in: group.id, of: workspace.id, on: serverID)
        follow(tabID, in: group.id)
    }

    /// Selection belongs to each device, so this one moves to what it just made.
    private func follow(_ tabID: TabID, in groupID: TabGroupID) {
        focusedGroupID = groupID
        selectedTabs[groupID] = tabID
        if usesWideLayout {
            if validMaximizedGroupID != nil { setMaximised(groupID) }
        } else {
            tabChosenHere = tabID
            scene.selectPane(PaneSelection(groupID: groupID, tabID: tabID), for: workspace.id)
        }
    }

    private func groupIDs(in node: RemotePaneLayout) -> [TabGroupID] {
        switch node {
        case .group(let id): [id]
        case .split(_, _, let children, _): children.flatMap { groupIDs(in: $0) }
        }
    }

    private func layoutView(_ node: RemotePaneLayout) -> AnyView {
        switch node {
        case .group(let id):
            return AnyView(groupPane(id))
        case .split(_, let orientation, let children, let weights):
            return AnyView(ReservedRegionSplitView(horizontal: orientation == .horizontal,
                                                   itemCount: children.count, weights: weights) { index in
                layoutView(children[index])
            })
        }
    }
}
