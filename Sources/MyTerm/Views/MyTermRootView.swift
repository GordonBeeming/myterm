import AppKit
import MyTermCore
import MyTermUI
import SwiftUI
import UniformTypeIdentifiers

private struct SidebarRenderedHeightPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension View {
    func captureSidebarRenderedHeight(_ height: Binding<CGFloat>) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: SidebarRenderedHeightPreferenceKey.self,
                    value: geometry.size.height
                )
                .allowsHitTesting(false)
            }
        }
        .onPreferenceChange(SidebarRenderedHeightPreferenceKey.self) {
            height.wrappedValue = $0
        }
    }
}

struct MyTermRootView: View {
    let startup: MyTermStartup

    var body: some View {
        if let model = startup.model {
            WorkspaceContentView(model: model)
                .environment(\.agentIndicatorAppearance, model.agentIndicatorAppearance)
                .onAppear { startup.markStartupSucceeded() }
        } else {
            VStack {
                ContentUnavailableView(
                    "MyTerm could not start",
                    systemImage: "exclamationmark.triangle",
                    description: Text(startup.errorDescription ?? "An unknown startup error occurred.")
                )
                HStack {
                    Button("Restore Configuration Backup…") { startup.restoreConfigurationBackup() }
                    Button("Show Configuration Folder") { startup.showConfigurationFolder() }
                    if startup.canRecoverToStable {
                        Button("Return to Stable…") { startup.recoverToStable() }
                    }
                }
                .disabled(startup.isRecoveringToStable)
                if startup.isRecoveringToStable {
                    ProgressView("Preparing stable recovery…")
                    Text(startup.recoveryUpdate?.installationOutput ?? "Checking for a stable release…")
                        .font(.caption).lineLimit(3)
                }
            }.padding()
        }
    }
}

/// The backlog of agents waiting for the user, reached from a bell in the toolbar.
///
/// The bell stays in place when nothing is waiting, so the toolbar never reflows, and it carries a
/// count only when there is one. Opening a row goes to that tab, which is also what reads the entry.
private struct AgentNotificationsButton: View {
    @Bindable var model: AppModel
    @Environment(\.agentIndicatorAppearance) private var indicatorAppearance

    var body: some View {
        let items = model.agentNotificationItems
        Button {
            model.isAgentNotificationsPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "bell")
                    .symbolRenderingMode(.hierarchical)
                if !items.isEmpty {
                    Text("\(items.count)")
                        .font(Theme.Font.ui(12, weight: .semibold).monospacedDigit())
                }
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                // A waiting question and the bell share the selected question colour.
                items.isEmpty ? Color.clear : indicatorAppearance.questionColor.indicatorColor.opacity(0.16),
                in: RoundedRectangle(cornerRadius: Theme.Radius.control)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.control))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel(count: items.count))
        .help(items.isEmpty ? "Notifications" : "Notifications (\(items.count) waiting)")
        .popover(isPresented: $model.isAgentNotificationsPresented, arrowEdge: .bottom) {
            AgentNotificationsList(model: model)
        }
    }

    private func accessibilityLabel(count: Int) -> String {
        switch count {
        case 0: "Notifications, none waiting"
        case 1: "Notifications, 1 waiting"
        default: "Notifications, \(count) waiting"
        }
    }
}

/// Pure geometry for sizing the notification list's scroll area from measured row heights.
///
/// Kept free of SwiftUI so the "how tall" math is unit-testable without hosting a view.
enum AgentNotificationsScrollLayout {
    /// A glance should cover a working set of agents without the popover turning into a window.
    static let maxVisibleRows = 5

    /// How much of the next row to reveal below the visible set, as a fraction of a row's height,
    /// so a longer backlog reads as "scroll for more" rather than a hard, unexplained cutoff.
    private static let nextRowPeekFraction: CGFloat = 0.4

    static let estimatedRowHeight: CGFloat = 52

    // Missing measurements retain their positions so a later row cannot stand in for an earlier one.
    static func scrollHeight(
        rowHeights: [CGFloat?],
        dividerHeight: CGFloat,
        totalRowCount: Int
    ) -> CGFloat {
        guard totalRowCount > 0 else { return 0 }
        let visibleCount = min(totalRowCount, maxVisibleRows)
        let measured = rowHeights.prefix(visibleCount).compactMap { $0 }.filter { $0.isFinite && $0 > 0 }
        let estimate = measured.isEmpty ? estimatedRowHeight : measured.reduce(0, +) / CGFloat(measured.count)
        func height(at index: Int) -> CGFloat {
            guard rowHeights.indices.contains(index), let height = rowHeights[index],
                  height.isFinite, height > 0 else { return estimate }
            return height
        }
        let rowsHeight = (0..<visibleCount).reduce(CGFloat.zero) { $0 + height(at: $1) }
        let spacing = max(0, dividerHeight)
        let visibleHeight = rowsHeight + spacing * CGFloat(visibleCount - 1)
        guard totalRowCount > maxVisibleRows else { return visibleHeight }
        return visibleHeight + spacing + height(at: maxVisibleRows) * nextRowPeekFraction
    }
}

private struct AgentNotificationsList: View {
    @Bindable var model: AppModel

    @State private var rowHeights: [AgentNotificationItem.ID: CGFloat] = [:]
    private let rowSpacing: CGFloat = 2

    var body: some View {
        // Read here rather than taking a copy from the bell, so an agent that reports while the
        // popover is open changes the list the user is looking at.
        let items = model.agentNotificationItems
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Notifications")
                    .font(Theme.Font.ui(13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Text("\(items.count) waiting")
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                Button("Clear all") { model.clearAgentNotifications() }
                    .buttonStyle(.borderless)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textPrimary)
                    .disabled(items.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            if items.isEmpty {
                Text("Nothing is waiting for you.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 14)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(items) { item in
                            AgentNotificationRow(
                                item: item,
                                workspace: model.workspaces.first { $0.id == item.workspaceID }
                            ) {
                                model.isAgentNotificationsPresented = false
                                model.openAgentNotification(item)
                            }
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                rowHeights[item.id] = $0
                            }
                        }
                    }
                }
                .frame(
                    height: AgentNotificationsScrollLayout.scrollHeight(
                        rowHeights: items.prefix(AgentNotificationsScrollLayout.maxVisibleRows + 1)
                            .map { rowHeights[$0.id] },
                        dividerHeight: rowSpacing,
                        totalRowCount: items.count
                    )
                )
            }
            Text("Opening one goes to its tab and clears it.")
                .font(Theme.Font.ui(11.5))
                .foregroundStyle(Theme.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
        }
        .frame(width: 380)
        .background(Theme.surfaceRaised)
    }
}

private struct AgentNotificationRow: View {
    let item: AgentNotificationItem
    let workspace: Workspace?
    let open: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 10) {
                AgentChefBadge(state: item.activity, side: 18)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(item.activity.attentionDescription)
                            .font(Theme.Font.ui(13, weight: .medium))
                            .foregroundStyle(Theme.textStrong)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        (Text(item.date, style: .relative) + Text(" ago"))
                            .font(Theme.Font.ui(11.5).monospacedDigit())
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    HStack(spacing: 6) {
                        if let emoji = workspace?.emoji, !emoji.isEmpty {
                            Text(emoji)
                        }
                        Text(workspace?.title ?? item.workspaceTitle)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("›")
                            .foregroundStyle(Theme.textTertiary)
                        Text(item.tabTitle)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .fill(isHovering ? Theme.hoverFill : .clear)
            )
            .padding(.horizontal, 6)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(
            "\(item.activity.attentionDescription), \(item.workspaceTitle), \(item.tabTitle)"
        )
        .accessibilityHint("Opens the tab and clears the notification")
    }
}

private struct WorkspaceContentView: View {
    @Bindable var model: AppModel
    @AppStorage(SessionInboxSection.sidebarSettingKey) private var showsInboxInSidebar = false

    private var sessionInboxButton: some View {
        Button("Session inbox",
               systemImage: showsInboxInSidebar && model.isSidebarInboxShown ? "tray.fill" : "tray") {
            model.showSessionInbox()
        }
    }

    private var columnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { model.isSidebarVisible ? .all : .detailOnly },
            set: { model.isSidebarVisible = $0 != .detailOnly }
        )
    }

    private var isRenamingWorkspace: Binding<Bool> {
        Binding(
            get: { model.workspaceBeingRenamedID != nil },
            set: { if !$0 { model.workspaceBeingRenamedID = nil } }
        )
    }

    private var isRenamingFolder: Binding<Bool> {
        Binding(
            get: { model.folderBeingRenamedID != nil },
            set: { if !$0 { model.folderBeingRenamedID = nil } }
        )
    }

    private var isEditingWorkspaceEmoji: Binding<Bool> {
        Binding(
            get: { model.workspaceEmojiBeingEditedID != nil },
            set: { if !$0 { model.workspaceEmojiBeingEditedID = nil } }
        )
    }

    private var isRenamingTab: Binding<Bool> {
        Binding(
            get: { model.tabBeingRenamedID != nil },
            set: { if !$0 { model.cancelTabRename() } }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: columnVisibility) {
            if showsInboxInSidebar && model.isSidebarInboxShown {
                SidebarInboxView(model: model)
            } else {
                WorkspaceSidebar(model: model)
            }
        } detail: {
            VStack(spacing: 0) {
                if let recoveryNotice = model.recoveryNotice {
                    DismissibleBanner(
                        message: recoveryNotice.message,
                        systemImage: "wrench.and.screwdriver.fill",
                        tint: .orange,
                        accessibilityPrefix: "Workspace recovery",
                        dismissLabel: "Dismiss workspace recovery notice",
                        dismiss: model.dismissRecoveryNotice
                    )
                }
                if let errorDescription = model.errorDescription {
                    DismissibleBanner(
                        message: errorDescription,
                        systemImage: "exclamationmark.triangle.fill",
                        tint: .red,
                        accessibilityPrefix: "Error",
                        dismissLabel: "Dismiss error",
                        dismiss: model.dismissError
                    )
                }
                ActiveTabView(model: model)
            }
        }
        .navigationTitle(model.selectedWorkspace.displayTitle)
        .overlay {
            if model.isJumpPalettePresented { JumpPaletteView(model: model) }
        }
        .alert(
            "MyTerm does not open this kind of link",
            isPresented: Binding(
                get: { model.refusedConversationLink != nil },
                set: { if !$0 { model.refusedConversationLink = nil } }),
            presenting: model.refusedConversationLink
        ) { link in
            Button("Copy link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.absoluteString, forType: .string)
            }
            Button("Cancel", role: .cancel) {}
        } message: { link in
            Text(link.absoluteString)
        }
        .sheet(isPresented: $model.isSessionInboxPresented) {
            SessionNavigationView(model: model)
        }
        .sheet(isPresented: $model.isTerminalSnippetsPresented) {
            TerminalSnippetsView(model: model)
        }
        .sheet(isPresented: isRenamingWorkspace) {
            RenameItemSheet(
                title: "Rename Workspace",
                fieldLabel: "Workspace name",
                text: $model.workspaceRenameDraft,
                cancel: { model.workspaceBeingRenamedID = nil },
                commit: model.commitWorkspaceRename
            )
        }
        .sheet(isPresented: isRenamingTab) {
            RenameItemSheet(
                title: "Rename Tab",
                fieldLabel: "Tab name",
                text: $model.tabRenameDraft,
                allowsEmpty: true,
                message: "Leave the name empty to use the automatic title.",
                cancel: model.cancelTabRename,
                commit: model.commitTabRename
            )
        }
        .sheet(isPresented: isEditingWorkspaceEmoji) {
            RenameItemSheet(
                title: "Workspace Emoji",
                fieldLabel: "Emoji prefix",
                text: $model.workspaceEmojiDraft,
                allowsEmpty: true,
                message: "Add an emoji before the workspace name, or leave this empty to remove it.",
                cancel: { model.workspaceEmojiBeingEditedID = nil },
                commit: model.commitWorkspaceEmoji
            )
        }
        .sheet(isPresented: $model.isCreatingFolder) {
            RenameItemSheet(
                title: "New Folder",
                fieldLabel: "Folder name",
                text: $model.newFolderDraft,
                primaryActionLabel: "Create",
                message: "Folders keep related workspaces together and can be collapsed.",
                cancel: { model.isCreatingFolder = false },
                commit: model.commitFolderCreation
            )
        }
        .sheet(isPresented: isRenamingFolder) {
            RenameItemSheet(
                title: "Rename Folder",
                fieldLabel: "Folder name",
                text: $model.folderRenameDraft,
                cancel: { model.folderBeingRenamedID = nil },
                commit: model.commitFolderRename
            )
        }
        .toolbar {
            // The inbox opens in the sidebar with this setting, so its button sits on that side.
            if showsInboxInSidebar {
                ToolbarItem(placement: .navigation) { sessionInboxButton }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Jump to…", systemImage: "magnifyingglass") {
                    model.toggleJumpPalette()
                }
                if !showsInboxInSidebar { sessionInboxButton }
                Button(action: { model.createTerminalTab() }) {
                    Label("New Terminal Tab", systemImage: "plus.rectangle.on.rectangle")
                }
                .accessibilityLabel("New terminal tab")

                Button(action: { model.createBrowserTab() }) {
                    Label("New Browser Tab", systemImage: "globe")
                }
                .accessibilityLabel("New browser tab")

                Menu("Split", systemImage: "rectangle.split.2x1") {
                    Button("Split Right") { model.splitFocusedTerminal(orientation: .horizontal) }
                    Button("Split Below") { model.splitFocusedTerminal(orientation: .vertical) }
                    ServerChoiceMenu(title: "Split on", model: model) { server in
                        Button("Right") { model.splitFocusedTerminal(orientation: .horizontal, on: server) }
                        Button("Below") { model.splitFocusedTerminal(orientation: .vertical, on: server) }
                    }
                }

                if model.showsAgentNotificationBell {
                    AgentNotificationsButton(model: model)
                }
            }
        }
    }
}

/// What a sidebar row needs to take part in the drag in flight: the rows as they are currently
/// shown (the model with any open preview applied), the workspaces as the model stores them, and
/// the sidebar's handling of what the row resolves under the pointer.
private struct SidebarDropSession {
    let workspaces: [Workspace]
    let folders: [WorkspaceFolder]
    /// The model's workspaces with no preview applied. A folder row files against these, because
    /// a preview can already be showing the dragged workspace inside that folder.
    let storedWorkspaces: [Workspace]
    let previewing: SidebarDropPreviewing
    let commit: (SidebarDropFeedback) -> Bool
    /// Changes only when the order, membership, folders or pinning a drag reads from other rows
    /// change. Rows compare this one number instead of each building and comparing its own array.
    let layoutKey: Int
}

private struct WorkspaceSidebar: View {
    @Bindable var model: AppModel
    @State private var activeDragItem: SidebarDragItem?
    @State private var dropPreview: SidebarDropPreview?
    @State private var pendingPreviewClose: UUID?
    /// A row under the pointer would accept the drag, so a drop may still be on its way.
    @State private var isOverDropTarget = false
    @State private var isUnfiledDropTargeted = false
    @State private var commandKey = CommandKeyObserver()
    @AppStorage(CommandKeyObserver.showsWorkspaceNumbersKey) private var showsWorkspaceNumbers = false

    /// Shown on each row while ⌘ is held on its own, so the number keys can be learned by looking.
    private var shortcutNumbers: [WorkspaceID: Int] {
        guard commandKey.isCommandHeldAlone else { return [:] }
        let numbered = model.numberedWorkspaces.prefix(MyTermCommandShortcuts.selectWorkspaceByNumber.count)
        return Dictionary(uniqueKeysWithValues: numbered.enumerated().map { ($0.element.id, $0.offset + 1) })
    }

    private var previewedWorkspaces: [Workspace] {
        SidebarDropCalculations.previewedWorkspaces(model.workspaces, applying: dropPreview)
    }

    private var previewedFolders: [WorkspaceFolder] {
        SidebarDropCalculations.previewedFolders(model.folders, applying: dropPreview)
    }

    private var ungroupedWorkspaces: [Workspace] {
        ordered(previewedWorkspaces.filter { $0.folderID == nil })
    }

    private var filedRows: [SidebarVisibleRow] {
        SidebarVisibleRows.filed(folders: previewedFolders, workspaces: previewedWorkspaces)
    }

    private var dropSession: SidebarDropSession {
        SidebarDropSession(
            workspaces: previewedWorkspaces,
            folders: previewedFolders,
            storedWorkspaces: model.workspaces,
            previewing: SidebarDropPreviewing(apply: applyDropFeedback, exited: rowDropExited),
            commit: commitDrop,
            layoutKey: SidebarDropSlot.layoutKey(of: previewedWorkspaces)
        )
    }

    var body: some View {
        let session = dropSession
        let folders = previewedFolders
        let foldersByID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        let workspacesByID = Dictionary(uniqueKeysWithValues: previewedWorkspaces.map { ($0.id, $0) })
        let shortcutNumbers = shortcutNumbers
        let nextFolderIDs = Dictionary(uniqueKeysWithValues: zip(folders, folders.dropFirst()).map {
            ($0.0.id, $0.1.id)
        })
        List(selection: Binding(
            get: { model.store.selectedWorkspaceID },
            set: { workspaceID in model.selectWorkspace(workspaceID) }
        )) {
            ForEach(filedRows) { row in
                filedRow(
                    row,
                    foldersByID: foldersByID,
                    workspacesByID: workspacesByID,
                    nextFolderIDs: nextFolderIDs,
                    dropSession: session
                )
            }

            ForEach(ungroupedWorkspaces) { workspace in
                WorkspaceSidebarRow(
                    model: model,
                    row: SidebarWorkspaceRowModel(workspace: workspace, model: model),
                    rowHeight: sidebarRowHeight,
                    indentation: 0,
                    shortcutNumber: shortcutNumbers[workspace.id],
                    activeDragItem: $activeDragItem,
                    dropSession: session
                )
                .equatable()
                // List selection reads the tag on the ForEach's direct child, which `.equatable()`
                // makes the wrapper. A tag only inside the row is invisible to it and clicks select
                // nothing.
                .tag(workspace.id)
            }
        }
        .listStyle(.sidebar)
        .onMiddleClickTarget(perform: model.deleteWorkspace)
        .onDoubleClickTarget(perform: toggleFolderExpansion)
        .scrollContentBackground(.hidden)
        .background(Theme.sidebarGround)
        .environment(\.defaultMinListRowHeight, SidebarRowMetrics.rowHeight)
        .onAppear { if showsWorkspaceNumbers { commandKey.start() } }
        .onDisappear { commandKey.stop() }
        .onChange(of: showsWorkspaceNumbers) { _, shows in
            if shows { commandKey.start() } else { commandKey.stop() }
        }
        .navigationSplitViewColumnWidth(min: 220, ideal: 280, max: 480)
        .onChange(of: activeDragItem) { _, item in
            // The drag ending anywhere, including a cancel over the terminal, closes the preview.
            if item == nil {
                setDropPreview(nil)
                isOverDropTarget = false
            }
        }
        .task(id: activeDragItem) {
            guard activeDragItem != nil else { return }
            await endDragOnceReleased()
        }
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 10) {
                Menu {
                    Button("New Workspace", systemImage: "rectangle.stack.badge.plus") {
                        model.createWorkspace()
                    }
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        model.beginCreatingFolder()
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Add workspace or folder")
                .help("Add Workspace or Folder")

                Button {
                    model.deleteWorkspace(model.store.selectedWorkspaceID)
                } label: {
                    Image(systemName: "minus")
                }
                .buttonStyle(.borderless)
                .frame(width: 30, height: 30)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Close selected workspace")
                .help("Close Workspace")
                Spacer()
                if let release = model.updates.unskippedRelease {
                    Button {
                        model.presentAvailableUpdate()
                    } label: {
                        Label("Update to \(release.version.description)", systemImage: "arrow.down.circle.fill")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.borderless)
                    .frame(width: 30, height: 30)
                    .accessibilityLabel("Update available, version \(release.version.description)")
                    .help("Update Available — \(release.version.description)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.sidebarGround)
            .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
            .overlay {
                if isUnfiledDropTargeted && acceptsActiveDragItem(in: nil) {
                    Label("Move to top level", systemImage: "tray")
                        .font(.callout)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule())
                }
            }
            .dropDestination(for: SidebarDragItem.self) { items, _ in
                moveWorkspaces(items, to: nil)
            } isTargeted: {
                isUnfiledDropTargeted = $0
                if $0 { applyDropFeedback(.none) }
            }
        }
    }

    private var sidebarRowHeight: CGFloat {
        SidebarRowMetrics.rowHeight
    }

    @ViewBuilder
    private func filedRow(
        _ row: SidebarVisibleRow,
        foldersByID: [WorkspaceFolderID: WorkspaceFolder],
        workspacesByID: [WorkspaceID: Workspace],
        nextFolderIDs: [WorkspaceFolderID: WorkspaceFolderID],
        dropSession: SidebarDropSession
    ) -> some View {
        switch row {
        case .folder(let folderID):
            if let folder = foldersByID[folderID] {
                WorkspaceFolderRow(
                    model: model,
                    folder: folder,
                    nextFolderID: nextFolderIDs[folder.id],
                    rowHeight: sidebarRowHeight,
                    activeDragItem: $activeDragItem,
                    dropSession: dropSession
                )
            }
        case .workspace(let workspaceID):
            if let workspace = workspacesByID[workspaceID] {
                WorkspaceSidebarRow(
                    model: model,
                    row: SidebarWorkspaceRowModel(workspace: workspace, model: model),
                    rowHeight: sidebarRowHeight,
                    indentation: SidebarRowMetrics.filedWorkspaceIndent,
                    shortcutNumber: shortcutNumbers[workspace.id],
                    activeDragItem: $activeDragItem,
                    dropSession: dropSession
                )
                .equatable()
                .tag(workspace.id)
            }
        }
    }

    /// A drop on a row ends the drag itself, but a drop anywhere else, or a cancel, tells no row,
    /// and the source row would stay dimmed. Once the button is up the drag is over, but while a row
    /// under the pointer would accept it the drop may still be on its way: clearing the drag first
    /// would make that row refuse it. That wait is bounded, because Esc over an accepting row
    /// cancels with no drop and no exit, and the row must not stay dimmed.
    private func endDragOnceReleased() async {
        var releasedAt: ContinuousClock.Instant?
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
            guard NSEvent.pressedMouseButtons & 1 == 0 else {
                releasedAt = nil
                continue
            }
            let released = releasedAt ?? .now
            releasedAt = released
            let waited = ContinuousClock.now - released
            guard waited >= .milliseconds(500), !isOverDropTarget || waited >= .seconds(3) else { continue }
            activeDragItem = nil
            return
        }
    }

    private func toggleFolderExpansion(_ folderID: WorkspaceFolderID) {
        guard let folder = model.folders.first(where: { $0.id == folderID }) else { return }
        model.setFolderExpanded(folderID, isExpanded: !folder.isExpanded)
    }

    private func setDropPreview(_ preview: SidebarDropPreview?) {
        pendingPreviewClose = nil
        guard dropPreview != preview else { return }
        withAnimation(.snappy(duration: 0.2)) {
            dropPreview = preview
        }
    }

    private func applyDropFeedback(_ feedback: SidebarDropFeedback) {
        isOverDropTarget = feedback != .none
        switch feedback {
        case .none, .highlight:
            setDropPreview(nil)
        case .preview(let preview):
            setDropPreview(preview)
        case .keep:
            pendingPreviewClose = nil
        }
    }

    /// Rows only learn that the pointer left them, not where it went. Crossing from one row to the
    /// next reports an exit and then an entry in the same pass, so the exit alone must not close
    /// the preview or every crossing would snap the rows back and forth. The close is deferred
    /// long enough for a neighbouring row's entry to cancel it; only a pointer that has really
    /// left the rows lets it run.
    private func rowDropExited() {
        let token = UUID()
        pendingPreviewClose = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard pendingPreviewClose == token else { return }
            isOverDropTarget = false
            setDropPreview(nil)
        }
    }

    /// Commits the order the sidebar is showing. Clearing the preview and moving the model in
    /// the same pass leaves the rendered rows exactly where they are, so a drop never animates.
    private func commitDrop(_ feedback: SidebarDropFeedback) -> Bool {
        let preview: SidebarDropPreview?
        switch feedback {
        case .preview(let next):
            preview = next
        case .keep:
            preview = dropPreview
        case .none, .highlight:
            preview = nil
        }
        pendingPreviewClose = nil
        isOverDropTarget = false
        dropPreview = nil
        activeDragItem = nil
        // A device can delete the dragged item while the drag is still in the user's hand. The
        // drop then has nothing to move, and an "unavailable" banner would blame the user for it.
        switch preview {
        case .workspace(let sourceID, let folderID, let isPinned, let before):
            guard model.workspaces.contains(where: { $0.id == sourceID }) else { return false }
            model.moveWorkspace(sourceID, to: folderID, before: before, isPinned: isPinned)
            return true
        case .folder(let sourceID, let before):
            guard model.folders.contains(where: { $0.id == sourceID }) else { return false }
            model.moveFolder(sourceID, before: before)
            return true
        case nil:
            return false
        }
    }

    private func ordered(_ workspaces: [Workspace]) -> [Workspace] {
        workspaces.filter(\.isPinned) + workspaces.filter { !$0.isPinned }
    }

    private func moveWorkspaces(_ items: [SidebarDragItem], to folderID: WorkspaceFolderID?) -> Bool {
        guard items.count == 1,
              case .workspace(let sourceID) = items.first,
              let source = model.workspaces.first(where: { $0.id == sourceID }),
              SidebarDropCalculations.containerAcceptsWorkspace(source: source, folderID: folderID) else {
            return false
        }
        model.moveWorkspace(sourceID, to: folderID)
        activeDragItem = nil
        return true
    }

    private func acceptsActiveDragItem(in folderID: WorkspaceFolderID?) -> Bool {
        SidebarDropCalculations.containerAcceptsDragItem(
            activeDragItem,
            folderID: folderID,
            workspaces: model.workspaces,
            folders: model.folders
        )
    }
}

/// The leading space the sidebar rows share.
///
/// A workspace filed in a folder lines its title up with the folder's title. Anything less leaves the
/// workspace hanging to the left of the folder it belongs to, which reads as a sibling of the folder
/// rather than as something inside it.
private enum SidebarRowMetrics {
    /// The folder row's disclosure chevron.
    /// One density for every sidebar: compact rows, so more workspaces stay in view.
    static let rowHeight: CGFloat = 24
    static let disclosureWidth: CGFloat = 16
    static let disclosureSpacing: CGFloat = 8
    static let folderIconWidth: CGFloat = 16
    static let minimumBadgedTitleWidth: CGFloat = 44

    // The native sidebar selection extends into the list's padding around the row content.
    static let selectionHorizontalOverhang: CGFloat = 6
    static let selectionVerticalOverhang: CGFloat = 4
    static let selectionCornerRadius: CGFloat = 5

    static let filedWorkspaceIndent = disclosureWidth + disclosureSpacing + folderIconWidth + disclosureSpacing
}

private struct WorkspaceSidebarRow: View, @preconcurrency Equatable {
    let model: AppModel
    let row: SidebarWorkspaceRowModel
    let rowHeight: CGFloat
    let indentation: CGFloat
    let shortcutNumber: Int?
    @Binding var activeDragItem: SidebarDragItem?
    let dropSession: SidebarDropSession

    @Environment(\.openWindow) private var openWindow
    @State private var dropFeedback: SidebarDropFeedback = .none
    @State private var renderedRowHeight: CGFloat = 0
    @State private var isHovering = false

    /// What decides whether the row needs drawing again. The drop session carries closures and the
    /// whole workspace list, which would make every row unequal on every change, so only the slots
    /// a drag reads from other rows take part. The bindings and the observation of the body
    /// invalidate the row on their own.
    static func == (lhs: WorkspaceSidebarRow, rhs: WorkspaceSidebarRow) -> Bool {
        lhs.row == rhs.row
            && lhs.rowHeight == rhs.rowHeight
            && lhs.indentation == rhs.indentation
            && lhs.shortcutNumber == rhs.shortcutNumber
            && lhs.dropSession.layoutKey == rhs.dropSession.layoutKey
    }

    private var agentAttention: AgentActivity? { row.attention }

    private var claudeAccount: ClaudeAccount? { row.claudeAccount }

    private var hasTerminalNotice: Bool { row.hasTerminalNotice }

    private var workspace: SidebarWorkspaceRowModel { row }

    private var accessibilityLabel: String {
        let pinned = workspace.isPinned
            ? "Pinned workspace \(workspace.displayTitle)"
            : "Workspace \(workspace.displayTitle)"
        let flagged = hasTerminalNotice ? "\(pinned), terminal needs attention" : pinned
        let account = row.claudeAccountLabel.map { "\(flagged), Claude account \($0)" } ?? flagged
        let name = row.conversationState.map { "\(account), conversation \(ConversationWording.stateDescription($0))" }
            ?? account
        if let agentAttention, agentAttention.showsCook {
            return "\(name), \(agentAttention.attentionDescription)"
        }
        if row.showsIdleAgentIcon, let identity = row.agentIdentity {
            return "\(name), running \(identity.displayName)"
        }
        return name
    }

    var body: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                if let emoji = workspace.emoji, !emoji.isEmpty {
                    Text(emoji)
                        .frame(width: 18)
                }
                Text(workspace.title)
                    .font(Theme.Font.ui(13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? Theme.textStrong : Theme.textPrimary.opacity(0.85))
                    .lineLimit(1)
                    .frame(minWidth: claudeAccount == nil ? nil : SidebarRowMetrics.minimumBadgedTitleWidth,
                           alignment: .leading)
                if workspace.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(Theme.textTertiary)
                        .accessibilityHidden(true)
                }
                if hasTerminalNotice {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .help("A terminal in this workspace needs attention")
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let claudeAccount {
                ClaudeAccountBadge(account: claudeAccount, label: row.claudeAccountLabel ?? "")
                    .layoutPriority(1)
            }
            AgentSlot(
                attention: row.slotActivity,
                identity: row.agentIdentity,
                showsIdleIdentity: row.showsIdleAgentIcon
            )
            .accessibilityHidden(true)
            .padding(.trailing, 2)
            if let shortcutNumber {
                Text("⌘\(shortcutNumber)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3, style: .continuous).fill(.quaternary))
                    .padding(.trailing, 2)
                    .accessibilityHidden(true)
            }
        }
        .padding(.leading, indentation)
        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
        .listRowBackground(Color.clear)
        .tag(workspace.id)
        .accessibilityLabel(accessibilityLabel)
        // Without a shape the drag and drop only reach drawn content, never the gaps between it.
        .contentShape(Rectangle())
        .draggable(beginDrag()) {
            Text(workspace.displayTitle)
        }
        .onDrop(of: [.mytermSidebarItem], delegate: dropDelegate)
        // The List draws selection. Keep hover separate from the workspace's own tint.
        .background {
            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                .fill(workspaceBackgroundColor)
                .overlay {
                    if isHovering && !isSelected && activeDragItem == nil {
                        RoundedRectangle(cornerRadius: SidebarRowMetrics.selectionCornerRadius, style: .continuous)
                            .fill(Theme.hoverFill)
                            .padding(.horizontal, -SidebarRowMetrics.selectionHorizontalOverhang)
                            .padding(.vertical, -SidebarRowMetrics.selectionVerticalOverhang)
                    }
                }
                .allowsHitTesting(false)
        }
        // The row in the list stands in for the item in the user's hand: it shows where the drop
        // will land, so it reads as a placeholder rather than a second copy.
        .opacity(isDragSource ? 0.4 : 1)
        .captureSidebarRenderedHeight($renderedRowHeight)
        // Drag and drop wraps the row in AppKit interaction views. Keep the final hit shape outside
        // those wrappers so every visible part of the row still participates in List selection.
        .contentShape(.interaction, Rectangle())
        // The drag wrapper covers the whole row and keeps its clicks from reaching the List's
        // selection, so the row selects on its own tap.
        .simultaneousGesture(TapGesture().onEnded(selectWorkspace))
        .onHover { isHovering = $0 }
        .middleClickTarget(workspace.id)
        .contextMenu {
            Button("Workspace Settings…", systemImage: "gearshape") {
                model.prepareSettings(for: .workspace(workspace.id))
                openWindow(id: SettingsWindow.id)
            }
            Divider()
            Button(workspace.isPinned ? "Unpin Workspace" : "Pin Workspace") {
                model.setWorkspacePinned(workspace.id, isPinned: !workspace.isPinned)
            }
            Button("Rename Workspace…") { model.beginRenamingWorkspace(workspace.id) }
            Menu("Workspace Emoji") {
                ForEach(model.recentWorkspaceEmojis, id: \.self) { emoji in
                    if workspace.emoji == emoji {
                        Button {
                            model.setWorkspaceEmoji(workspace.id, emoji: emoji)
                        } label: {
                            Label(emoji, systemImage: "checkmark")
                        }
                    } else {
                        Button(emoji) {
                            model.setWorkspaceEmoji(workspace.id, emoji: emoji)
                        }
                    }
                }
                if !model.recentWorkspaceEmojis.isEmpty {
                    Divider()
                }
                if workspace.emoji != nil {
                    Button("Remove Emoji Prefix") {
                        model.setWorkspaceEmoji(workspace.id, emoji: nil)
                    }
                    Divider()
                }
                Button("New Emoji…") { model.beginEditingWorkspaceEmoji(workspace.id) }
            }
            Menu("Workspace Color") {
                Toggle(isOn: Binding(
                    get: { workspace.color == nil },
                    set: { isSelected in
                        if isSelected {
                            model.setWorkspaceColor(workspace.id, color: nil)
                        }
                    }
                )) {
                    Text("None")
                }
                Divider()
                ForEach(WorkspaceColor.allCases, id: \.self) { color in
                    Toggle(isOn: Binding(
                        get: { workspace.color == color },
                        set: { isSelected in
                            if isSelected {
                                model.setWorkspaceColor(workspace.id, color: color)
                            }
                        }
                    )) {
                        Label {
                            Text(color.displayName)
                        } icon: {
                            Image(nsImage: color.menuSwatchImage)
                                .renderingMode(.original)
                        }
                    }
                }
            }
            Divider()
            Menu("Move to Folder") {
                Button("Top level") { model.moveWorkspace(workspace.id, to: nil) }
                Divider()
                ForEach(model.folders) { folder in
                    Button(folder.title) { model.moveWorkspace(workspace.id, to: folder.id) }
                }
            }
            Button("Move Up") { model.moveWorkspace(workspace.id, offset: -1) }
                .disabled(!canMoveWorkspace(by: -1))
            Button("Move Down") { model.moveWorkspace(workspace.id, offset: 1) }
                .disabled(!canMoveWorkspace(by: 1))
            Divider()
            Button("Close Workspace", role: .destructive, action: closeWorkspace)
        }
        .accessibilityAction(named: "Move Workspace Up") {
            guard canMoveWorkspace(by: -1) else { return }
            model.moveWorkspace(workspace.id, offset: -1)
        }
        .accessibilityAction(named: "Move Workspace Down") {
            guard canMoveWorkspace(by: 1) else { return }
            model.moveWorkspace(workspace.id, offset: 1)
        }
    }

    // A reorder previews as the rows sliding apart, so this row keeps showing its own colour
    // rather than tinting as though the drop landed inside it.
    private var isSelected: Bool { row.isSelected }

    private func closeWorkspace() {
        model.deleteWorkspace(workspace.id)
    }

    /// The payload is built once per drag, as it starts. The preview can't mark the drag: SwiftUI
    /// keeps a row's preview after its first drag, so its `onAppear` never runs again and every
    /// later drag of the row would go unrecognised and be refused.
    private func beginDrag() -> SidebarDragItem {
        let item = SidebarDragItem.workspace(workspace.id)
        activeDragItem = item
        return item
    }

    private func selectWorkspace() {
        guard model.store.selectedWorkspaceID != workspace.id else { return }
        model.selectWorkspace(workspace.id)
    }

    private var workspaceBackgroundColor: Color {
        guard let color = workspace.color else { return .clear }
        return color.swiftUIColor.opacity(isSelected ? 0.30 : 0.18)
    }

    private var renderedRowHeightValue: CGFloat {
        SidebarDropCalculations.renderedHeight(measured: renderedRowHeight, minimum: rowHeight)
    }

    private var isDragSource: Bool {
        activeDragItem == .workspace(workspace.id)
    }

    private var dropDelegate: SidebarRowDropDelegate {
        SidebarRowDropDelegate(
            renderedHeight: { renderedRowHeightValue },
            feedback: { location in
                guard let target = dropSession.workspaces.first(where: { $0.id == row.id }) else { return .none }
                return SidebarDropCalculations.workspaceRowFeedback(
                    activeDragItem,
                    target: target,
                    locationY: location.y,
                    renderedHeight: renderedRowHeightValue,
                    in: dropSession.workspaces
                )
            },
            commit: dropSession.commit,
            preview: dropSession.previewing,
            current: $dropFeedback
        )
    }

    private func canMoveWorkspace(by offset: Int) -> Bool {
        guard offset != 0 else { return false }
        let siblings = model.workspaces.filter {
            $0.folderID == workspace.folderID && $0.isPinned == workspace.isPinned
        }
        guard let index = siblings.firstIndex(where: { $0.id == workspace.id }) else { return false }
        return siblings.indices.contains(index + offset)
    }
}

private struct WorkspaceFolderRow: View {
    let model: AppModel
    let folder: WorkspaceFolder
    let nextFolderID: WorkspaceFolderID?
    let rowHeight: CGFloat
    @Binding var activeDragItem: SidebarDragItem?
    let dropSession: SidebarDropSession

    @Environment(\.openWindow) private var openWindow
    @State private var dropFeedback: SidebarDropFeedback = .none
    @State private var renderedRowHeight: CGFloat = 0
    @State private var isHovering = false

    /// Matches the drag preview's rows and reverts with that preview when a drag is cancelled.
    private var workspaceCount: Int {
        dropSession.workspaces.lazy.filter { $0.folderID == folder.id }.count
    }

    var body: some View {
        HStack(spacing: SidebarRowMetrics.disclosureSpacing) {
            Button(action: toggleExpansion) {
                Image(systemName: folder.isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: SidebarRowMetrics.disclosureWidth, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(folder.isExpanded ? "Collapse \(folder.title)" : "Expand \(folder.title)")

            HStack(spacing: SidebarRowMetrics.disclosureSpacing) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(folder.color.swiftUIColor)
                    .frame(width: SidebarRowMetrics.folderIconWidth)
                Text(folder.title)
                    .font(Theme.Font.ui(13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Text("\(workspaceCount)")
                    .font(Theme.Font.ui(11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
                    .accessibilityLabel("Workspaces: \(workspaceCount)")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            // Everything but the chevron, whose own clicks already toggle the folder.
            .doubleClickTarget(folder.id)
        }
        .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
        // Without a shape the drag and drop only reach drawn content, never the gaps between it.
        .contentShape(Rectangle())
        .draggable(beginDrag()) {
            Label(folder.title, systemImage: "folder.fill")
        }
        .onDrop(of: [.mytermSidebarItem], delegate: dropDelegate)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(folderBackgroundColor)
                .allowsHitTesting(false)
        )
        .opacity(isDragSource ? 0.4 : 1)
        .captureSidebarRenderedHeight($renderedRowHeight)
        // Keep the final interaction shape outside drag/drop's AppKit wrappers so the entire
        // folder row stays a target for hover and the context menu.
        .contentShape(.interaction, Rectangle())
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Folder Settings…", systemImage: "gearshape") {
                model.prepareSettings(for: .folder(folder.id))
                openWindow(id: SettingsWindow.id)
            }
            Divider()
            Button("New Workspace") { model.createWorkspace(in: folder.id) }
            ServerChoiceMenu(title: "New Workspace on", model: model) { server in
                Button("Create") { model.createWorkspace(in: folder.id, on: server) }
            }
            Button("Rename Folder…") { model.beginRenamingFolder(folder.id) }
            Menu("Folder Color") {
                ForEach(WorkspaceFolderColor.allCases, id: \.self) { color in
                    Toggle(isOn: Binding(
                        get: { folder.color == color },
                        set: { isSelected in
                            if isSelected {
                                model.setFolderColor(folder.id, color: color)
                            }
                        }
                    )) {
                        Label {
                            Text(color.displayName)
                        } icon: {
                            Image(nsImage: color.menuSwatchImage)
                                .renderingMode(.original)
                        }
                    }
                }
            }
            Divider()
            Button("Move Folder Up") { moveFolder(by: -1) }
                .disabled(!canMoveFolder(by: -1))
            Button("Move Folder Down") { moveFolder(by: 1) }
                .disabled(!canMoveFolder(by: 1))
            Divider()
            Button("Remove Folder", role: .destructive) { model.deleteFolder(folder.id) }
        }
        .accessibilityAction(named: "Move Folder Up") {
            moveFolder(by: -1)
        }
        .accessibilityAction(named: "Move Folder Down") {
            moveFolder(by: 1)
        }
    }

    private func canMoveFolder(by offset: Int) -> Bool {
        guard offset != 0,
              let index = model.folders.firstIndex(where: { $0.id == folder.id }) else {
            return false
        }
        return model.folders.indices.contains(index + offset)
    }

    private var folderBackgroundColor: Color {
        if dropFeedback.isHighlighted { return Color.accentColor.opacity(0.12) }
        return isHovering && activeDragItem == nil ? Theme.hoverFill : .clear
    }

    private var renderedRowHeightValue: CGFloat {
        SidebarDropCalculations.renderedHeight(measured: renderedRowHeight, minimum: rowHeight)
    }

    private var isDragSource: Bool {
        activeDragItem == .folder(folder.id)
    }

    private var dropDelegate: SidebarRowDropDelegate {
        SidebarRowDropDelegate(
            renderedHeight: { renderedRowHeightValue },
            feedback: { location in
                SidebarDropCalculations.folderRowFeedback(
                    activeDragItem,
                    folderID: folder.id,
                    nextFolderID: nextFolderID,
                    locationY: location.y,
                    renderedHeight: renderedRowHeightValue,
                    storedWorkspaces: dropSession.storedWorkspaces,
                    folders: dropSession.folders
                )
            },
            commit: commitDrop,
            preview: dropSession.previewing,
            current: $dropFeedback
        )
    }

    /// A workspace filed into this folder is the one drop the sidebar-wide preview does not cover,
    /// so the row commits it itself; everything else is the previewed order.
    private func commitDrop(_ feedback: SidebarDropFeedback) -> Bool {
        guard feedback.isHighlighted else { return dropSession.commit(feedback) }
        guard case .workspace(let sourceID) = activeDragItem,
              model.workspaces.contains(where: { $0.id == sourceID }) else { return false }
        model.moveWorkspace(sourceID, to: folder.id)
        activeDragItem = nil
        return true
    }

    /// Built as the drag starts; see the workspace row for why the preview can't mark it.
    private func beginDrag() -> SidebarDragItem {
        let item = SidebarDragItem.folder(folder.id)
        activeDragItem = item
        return item
    }

    private func toggleExpansion() {
        model.setFolderExpanded(folder.id, isExpanded: !folder.isExpanded)
    }

    private func moveFolder(by offset: Int) {
        guard canMoveFolder(by: offset),
              let index = model.folders.firstIndex(where: { $0.id == folder.id }) else {
            return
        }

        let destinationIndex = index + offset
        let targetID: WorkspaceFolderID?
        if offset < 0 {
            targetID = model.folders[destinationIndex].id
        } else {
            let afterDestinationIndex = destinationIndex + 1
            targetID = model.folders.indices.contains(afterDestinationIndex)
                ? model.folders[afterDestinationIndex].id
                : nil
        }
        model.moveFolder(folder.id, before: targetID)
    }
}

private extension WorkspaceFolderColor {
    var displayName: String { rawValue.capitalized }
}
