import AppKit
import MyTermCore
import MyTermUI
import SwiftUI

enum MiddleClickInteraction {
    static func shouldClose(
        buttonNumber: Int,
        eventWindowNumber: Int,
        viewWindowNumber: Int?,
        locationInView: NSPoint,
        viewBounds: NSRect
    ) -> Bool {
        buttonNumber == 2
            && viewWindowNumber == eventWindowNumber
            && viewBounds.contains(locationInView)
    }

    static func target<ID: Hashable>(at location: CGPoint, in frames: [ID: CGRect]) -> ID? {
        let hits = frames.filter { $0.value.contains(location) }
        return hits.count == 1 ? hits.first?.key : nil
    }
}

private struct MiddleClickTargetBounds<ID: Hashable>: PreferenceKey {
    static var defaultValue: [ID: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [ID: Anchor<CGRect>], nextValue: () -> [ID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

extension View {
    func middleClickTarget<ID: Hashable>(_ id: ID) -> some View {
        anchorPreference(key: MiddleClickTargetBounds<ID>.self, value: .bounds) { [id: $0] }
    }

    func onMiddleClickTarget<ID: Hashable>(perform close: @escaping (ID) -> Void) -> some View {
        overlayPreferenceValue(MiddleClickTargetBounds<ID>.self) { bounds in
            GeometryReader { geometry in
                let frames = bounds.mapValues { geometry[$0] }
                // Resolve the click once against the rendered positions. Native overlays
                // inside lazy scrolling content can claim clicks aimed at another item.
                MiddleClickCloseHandler { location in
                    guard let id = MiddleClickInteraction.target(at: location, in: frames) else { return false }
                    close(id)
                    return true
                }
            }
            .allowsHitTesting(false)
        }
    }
}

@MainActor
final class LocalEventMonitorLifecycle {
    private var monitor: Any?

    var isMonitoring: Bool { monitor != nil }

    func start(install: () -> Any?) {
        guard monitor == nil else { return }
        monitor = install()
    }

    func stop(remove: (Any) -> Void) {
        guard let monitor else { return }
        self.monitor = nil
        remove(monitor)
    }
}

enum WorkspaceTabStripMetrics {
    // Stress fixtures use a representative slot; live strips resolve their width from the viewport.
    static let tabWidth: CGFloat = 136
    static var slotWidth: CGFloat { tabWidth + tabSpacing }

    static func resolvedTabWidth(availableWidth: CGFloat, count: Int) -> CGFloat {
        min(220, max(110, (availableWidth - 48) / CGFloat(max(1, count)) - tabSpacing))
    }
    static let tabHeight: CGFloat = 28
    static let tabSpacing: CGFloat = 4
    static let slide = Animation.easeInOut(duration: 0.18)
}

struct WorkspaceTabStrip: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroup: TabGroup
    let paneTabDragRegistrationID: PaneTabDragRegistrationID
    @State private var escapeMonitor = LocalEventMonitorLifecycle()

    var body: some View {
        let reorderPreview = model.paneTabReorderPreview(in: tabGroup.id)
        GeometryReader { geometry in
            let tabWidth = WorkspaceTabStripMetrics.resolvedTabWidth(availableWidth: geometry.size.width, count: tabGroup.tabs.count)
            ScrollViewReader { scrollProxy in
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: WorkspaceTabStripMetrics.tabSpacing) {
                            ForEach(Array(tabGroup.tabs.enumerated()), id: \.element.id) { entry in
                                tabItem(entry.element, at: entry.offset, reorderPreview: reorderPreview, tabWidth: tabWidth)
                                    .id(entry.element.id)
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .scrollIndicators(.hidden)
                    .frame(maxWidth: .infinity)
                    .frame(height: 28)
                    .onMiddleClickTarget(perform: model.closeTab)
                    .onAppear { scrollToSelectedTab(using: scrollProxy) }
                    .onChange(of: tabGroup.selectedTabID) { _, _ in
                        scrollToSelectedTab(using: scrollProxy)
                    }
                    .onChange(of: tabWidth) { _, _ in
                        scrollToSelectedTab(using: scrollProxy)
                    }

                    Divider().frame(height: 20)

                    Menu {
                        Button("New Terminal Tab") { model.createTerminalTab(in: tabGroup.id) }
                        Button("New Browser Tab") { model.createBrowserTab(in: tabGroup.id) }
                        if model.offersConversations {
                            Button("New Conversation") { model.createConversationTab(in: tabGroup.id) }
                        }
                        ServerChoiceMenu(title: "New on", model: model) { server in
                            Button("Terminal Tab") { model.createTerminalTab(in: tabGroup.id, on: server) }
                            Button("Browser Tab") { model.createBrowserTab(in: tabGroup.id, on: server) }
                            if model.offersConversations {
                                Button("Conversation") { model.createConversationTab(in: tabGroup.id, on: server) }
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .focusable(false)
                    .accessibilityLabel("Add tab to pane")
                    .help("Add Tab")
                }
                .padding(.horizontal, 8)
                .frame(height: 38)
                .background(Theme.paneHeader)
                .background(
                    PaneTabStripFrameReporter(
                        model: model,
                        workspaceID: workspaceID,
                        tabGroupID: tabGroup.id,
                        registrationID: paneTabDragRegistrationID
                    )
                )
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                    model.cancelPaneTabDrag()
                }
                .onChange(of: reorderPreview != nil, initial: true) { _, isDraggingOwnTab in
                    if isDraggingOwnTab {
                        startEscapeMonitor()
                    } else {
                        stopEscapeMonitor()
                    }
                }
                .onDisappear(perform: stopEscapeMonitor)
            }
        }
        .frame(height: 38)
    }

    private func startEscapeMonitor() {
        escapeMonitor.start {
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard event.keyCode == 53 else { return event }
                MainActor.assumeIsolated {
                    withAnimation(WorkspaceTabStripMetrics.slide) {
                        model.cancelPaneTabDragUntilRelease()
                    }
                }
                return nil
            }
        }
    }

    private func stopEscapeMonitor() {
        escapeMonitor.stop { NSEvent.removeMonitor($0) }
    }

    private func scrollToSelectedTab(using scrollProxy: ScrollViewProxy) {
        scrollProxy.scrollTo(tabGroup.selectedTabID, anchor: .center)
    }

    /// Focus only needs marking when there is another pane it could be in. A single pane, or one
    /// pane shown full screen, gets no mark at all.
    private var marksFocusedPane: Bool {
        let workspace = model.selectedWorkspace
        guard workspace.id == workspaceID,
              workspace.focusedTabGroupID == tabGroup.id,
              model.maximizedTabGroupID == nil else { return false }
        return workspace.orderedGroups.count > 1
    }

    private func tabItem(_ tab: MyTermCore.Tab, at index: Int, reorderPreview: PaneTabReorderPreview?, tabWidth: CGFloat) -> some View {
        let source = PaneTabDragSource(
            workspaceID: workspaceID,
            tabGroupID: tabGroup.id,
            tabID: tab.id
        )
        let isDragged = reorderPreview?.draggedTabID == tab.id
        let offset = reorderPreview?.offset(
            forTabAt: index,
            tabID: tab.id,
            slotWidth: tabWidth + WorkspaceTabStripMetrics.tabSpacing
        ) ?? 0
        let slotShift = reorderPreview?.slotShift(forTabAt: index) ?? 0
        return WorkspaceTabItem(
            tab: tab,
            source: source,
            isSelected: tab.id == tabGroup.selectedTabID,
            marksFocus: tab.id == tabGroup.selectedTabID && marksFocusedPane,
            isDragged: isDragged,
            title: title(for: tab),
            serverName: model.tabServerLabel(of: tab),
            shortServerName: model.tabShortLabel(of: tab),
            agentAttention: model.agentAttention(forTab: tab.id),
            agentIdentity: model.agentIdentity(forTab: tab.id),
            claudeAccount: model.claudeAccount(forTab: tab.id),
            claudeAccountLabel: model.claudeAccount(forTab: tab.id).map(model.claudeAccountLabel(for:)),
            showsIdleIdentity: model.showsIdleAgentIcon(forWorkspace: workspaceID),
            conversationState: model.conversationState(for: tab),
            tabWidth: tabWidth,
            select: { model.selectTab(tab.id, in: tabGroup.id) },
            rename: { model.beginRenamingTab(tab.id, in: tabGroup.id) },
            close: { model.closeTab(tab.id) },
            dragChanged: { location in model.updatePaneTabDrag(source: source, location: location) },
            dragEnded: { location in release(source: source, tab: tab, at: location) },
            dragCancelled: { model.cancelPaneTabDrag(ifSource: source) },
            moveToPreviousPane: { move(tab, relativeTo: tabGroup.id, offset: -1) },
            moveToNextPane: { move(tab, relativeTo: tabGroup.id, offset: 1) },
            moveToNewPane: { edge in move(tab, toNewPaneBeside: tabGroup.id, edge: edge) }
        )
        .middleClickTarget(tab.id)
        .offset(x: offset)
        .zIndex(isDragged ? 1 : 0)
        // Neighbours slide a whole slot at a time, so their offset animates on its own; the
        // dragged tab tracks the pointer verbatim and only animates when a transaction (drop or
        // cancel) asks it to.
        .animation(WorkspaceTabStripMetrics.slide, value: slotShift)
        // Insertion indexes are resolved against the frames reported here. `offset` moves what is
        // drawn but not the layout frame, so sitting outside it this reporter keeps publishing the
        // tab's slot rather than where it has slid to. Resolving against slots is what keeps the
        // preview stable: a tab that slides out of the pointer's way would otherwise carry its
        // midpoint across the pointer and immediately slide back.
        .background(
            PaneTabInsertionFrameReporter(
                model: model,
                workspaceID: workspaceID,
                tabGroupID: tabGroup.id,
                registrationID: paneTabDragRegistrationID,
                tabID: tab.id
            )
        )
    }

    private func release(source: PaneTabDragSource, tab: MyTermCore.Tab, at location: CGPoint) {
        let isClick = model.isPaneTabDragClick(source: source, releaseLocation: location)
        // The mouse-up location need not match the last hover, and the finish resolves its target
        // from the location it is given. One more hover update at that location brings the preview
        // target in line first, so the animation is chosen from the target the drop commits.
        model.updatePaneTabDrag(source: source, location: location)
        _ = withAnimation(releaseAnimation) {
            model.finishPaneTabDrag(source: source, finalLocation: location)
        }
        if isClick {
            model.selectTab(tab.id, in: tabGroup.id)
        }
    }

    /// A drop that keeps the tab in this strip (or sends it nowhere) settles with the same slide
    /// the preview used, so the committed order lands exactly where the gap was. A drop that
    /// changes the pane layout stays instant: animating a split resizes live terminals.
    private var releaseAnimation: Animation? {
        switch model.paneTabDragPreviewTarget {
        case nil:
            WorkspaceTabStripMetrics.slide
        case .tabStrip(let targetGroupID, _) where targetGroupID == tabGroup.id:
            WorkspaceTabStripMetrics.slide
        case .paneCenter(let targetGroupID) where targetGroupID == tabGroup.id:
            WorkspaceTabStripMetrics.slide
        default:
            nil
        }
    }

    private func title(for tab: MyTermCore.Tab) -> String {
        tab.customTitle ?? tab.automaticDisplayTitle
    }

    @discardableResult
    private func move(_ tab: MyTermCore.Tab, relativeTo groupID: TabGroupID, offset: Int) -> TabMovementResult? {
        let groups = model.selectedWorkspace.layout.orderedGroups
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return nil }
        let destinationIndex = index + offset
        guard groups.indices.contains(destinationIndex) else { return nil }
        return model.moveTab(
            workspaceID: workspaceID,
            sourceTabGroupID: groupID,
            tabID: tab.id,
            to: groups[destinationIndex].id,
            at: nil
        )
    }

    @discardableResult
    private func move(_ tab: MyTermCore.Tab, toNewPaneBeside groupID: TabGroupID, edge: PaneEdge) -> TabMovementResult {
        model.moveTabToNewGroup(
            workspaceID: workspaceID,
            sourceTabGroupID: groupID,
            tabID: tab.id,
            beside: groupID,
            edge: edge
        )
    }
}

private struct PaneTabStripFrameReporter: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let registrationID: PaneTabDragRegistrationID

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear
                .onAppear {
                    model.registerPaneTabDragTabStrip(
                        workspaceID: workspaceID,
                        tabGroupID: tabGroupID,
                        registrationID: registrationID,
                        frame: frame
                    )
                }
                .onChange(of: frame) { _, updatedFrame in
                    model.registerPaneTabDragTabStrip(
                        workspaceID: workspaceID,
                        tabGroupID: tabGroupID,
                        registrationID: registrationID,
                        frame: updatedFrame
                    )
                }
        }
    }
}

private struct PaneTabInsertionFrameReporter: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let registrationID: PaneTabDragRegistrationID
    let tabID: TabID

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            Color.clear
                .onAppear {
                    model.registerPaneTabDragTab(
                        workspaceID: workspaceID,
                        tabGroupID: tabGroupID,
                        registrationID: registrationID,
                        tabID: tabID,
                        frame: frame
                    )
                }
                .onChange(of: frame) { _, updatedFrame in
                    model.registerPaneTabDragTab(
                        workspaceID: workspaceID,
                        tabGroupID: tabGroupID,
                        registrationID: registrationID,
                        tabID: tabID,
                        frame: updatedFrame
                    )
                }
                .onDisappear {
                    model.unregisterPaneTabDragTab(
                        workspaceID: workspaceID,
                        tabGroupID: tabGroupID,
                        registrationID: registrationID,
                        tabID: tabID
                    )
                }
        }
    }
}

private struct WorkspaceTabItem: View {
    let tab: MyTermCore.Tab
    let source: PaneTabDragSource
    let isSelected: Bool
    let marksFocus: Bool
    let isDragged: Bool
    let title: String
    /// Set only for a tab on another server, so that a command is not typed on the wrong machine.
    let serverName: String?
    let shortServerName: String?
    let agentAttention: AgentActivity?
    let agentIdentity: AgentIdentity?
    let claudeAccount: ClaudeAccount?
    let claudeAccountLabel: String?
    let showsIdleIdentity: Bool
    let conversationState: ConversationState?
    let tabWidth: CGFloat
    let select: () -> Void
    let rename: () -> Void
    let close: () -> Void
    let dragChanged: (CGPoint) -> Void
    let dragEnded: (CGPoint) -> Void
    let dragCancelled: () -> Void
    let moveToPreviousPane: () -> Void
    let moveToNextPane: () -> Void
    let moveToNewPane: (PaneEdge) -> Void
    @State private var isHovering = false

    private var accessibilityValue: String {
        let state = isSelected ? "Selected tab" : "Tab"
        let value: String
        if let agentAttention, agentAttention.showsCook {
            value = "\(state), \(agentAttention.attentionDescription)"
        } else if showsIdleIdentity, let agentIdentity {
            value = "\(state), \(agentIdentity.displayName)"
        } else {
            value = state
        }
        return claudeAccountLabel.map { "\(value), Claude account \($0)" } ?? value
    }

    private var namedTitle: String { serverName.map { "\(title) · \($0)" } ?? title }

    private var helpText: String {
        guard let claudeAccount else { return namedTitle }
        return "\(namedTitle)\nClaude Code as \(claudeAccount.detail)"
    }

    private var titleText: some View {
        Text(title)
            .lineLimit(1)
            .truncationMode(.tail)
            .font(Theme.Font.ui(13, weight: isSelected ? .medium : .regular))
            .foregroundStyle(isSelected ? Theme.textStrong : Theme.textSecondary)
    }

    private func titled(_ suffix: String) -> some View {
        HStack(spacing: 6) {
            titleText
            Text("· \(suffix)")
                .lineLimit(1)
                .font(Theme.Font.ui(13))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 6) {
                AgentSlot(
                    attention: agentAttention ?? conversationState?.agentActivity,
                    identity: agentIdentity ?? tab.conversationSession?.agent.agentIdentity,
                    showsIdleIdentity: showsIdleIdentity
                ) {
                    Image(systemName: iconName)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                }
                // The title wins: the server's name is dropped before the title loses a letter, and stays
                // in the tooltip and the accessibility label.
                if let serverName {
                    ViewThatFits(in: .horizontal) {
                        titled(serverName)
                        if let shortServerName {
                            titled(shortServerName)
                        }
                        titleText
                    }
                } else {
                    titleText
                }
                Spacer(minLength: 18)
            }
            .padding(.horizontal, 8)
            .frame(width: tabWidth, height: WorkspaceTabStripMetrics.tabHeight, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                    .fill(backgroundStyle)
            }
            .overlay(alignment: .bottom) {
                if marksFocus {
                    UnevenRoundedRectangle(topLeadingRadius: 1, topTrailingRadius: 1, style: .continuous)
                        .fill(Theme.accent)
                        .frame(height: 2)
                        .padding(.horizontal, 6)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .shadow(color: .black.opacity(isDragged ? 0.22 : 0), radius: 4, y: 1)
            // The same press either selects the tab or drags it, decided on release by how far
            // the pointer travelled. The close button sits on top of this content, so a click on
            // it never reaches this gesture and cannot select the tab on its way to closing it.
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in dragChanged(value.location) }
                    .onEnded { value in dragEnded(value.location) }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(namedTitle)
            .accessibilityValue(conversationState.map(ConversationWording.stateDescription) ?? accessibilityValue)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, select)
            .help(helpText)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
            .focusable(false)
            .opacity(isSelected || isHovering ? 1 : 0)
            .allowsHitTesting(isSelected || isHovering)
            .accessibilityHidden(!(isSelected || isHovering))
            .accessibilityLabel("Close \(namedTitle) tab")
            .help("Close Tab")
            .padding(.trailing, 2)
        }
        .frame(width: tabWidth, height: WorkspaceTabStripMetrics.tabHeight)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .onDisappear(perform: dragCancelled)
        .contextMenu {
            Button("Rename Tab…", action: rename)
            Divider()
            Button("Move to Previous Pane", action: moveToPreviousPane)
            Button("Move to Next Pane", action: moveToNextPane)
            Menu("Move to New Pane") {
                Button("Left", action: { moveToNewPane(.left) })
                Button("Right", action: { moveToNewPane(.right) })
                Button("Above", action: { moveToNewPane(.top) })
                Button("Below", action: { moveToNewPane(.bottom) })
            }
            Divider()
            Button("Close Tab", action: close)
        }
        .accessibilityAction(named: "Move to previous pane", moveToPreviousPane)
        .accessibilityAction(named: "Move to next pane", moveToNextPane)
        .accessibilityAction(named: "Move to new left pane") { moveToNewPane(.left) }
        .accessibilityAction(named: "Move to new right pane") { moveToNewPane(.right) }
        .accessibilityAction(named: "Move to new pane above") { moveToNewPane(.top) }
        .accessibilityAction(named: "Move to new pane below") { moveToNewPane(.bottom) }
    }

    private var backgroundStyle: Color {
        if isSelected { return Theme.selectedFill }
        if isHovering { return Theme.hoverFill }
        return .clear
    }

    private var iconName: String {
        if tab.isConversation { return "bubble.left.and.bubble.right" }
        return tab.isBrowser ? "globe" : "terminal"
    }
}

private struct MiddleClickCloseHandler: NSViewRepresentable {
    let closeAt: (CGPoint) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(closeAt: closeAt) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.startMonitoring(view: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.closeAt = closeAt
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var closeAt: (CGPoint) -> Bool
        private weak var view: NSView?
        private let monitorLifecycle = LocalEventMonitorLifecycle()

        init(closeAt: @escaping (CGPoint) -> Bool) { self.closeAt = closeAt }

        func startMonitoring(view: NSView) {
            self.view = view
            monitorLifecycle.start {
                NSEvent.addLocalMonitorForEvents(matching: .otherMouseDown) { [weak self] event in
                    let shouldClose = MainActor.assumeIsolated {
                        guard let self, let view = self.view, !view.isHiddenOrHasHiddenAncestor else { return false }
                        let location = view.convert(event.locationInWindow, from: nil)
                        guard MiddleClickInteraction.shouldClose(
                            buttonNumber: event.buttonNumber,
                            eventWindowNumber: event.windowNumber,
                            viewWindowNumber: view.window?.windowNumber,
                            locationInView: location,
                            viewBounds: view.visibleRect
                        ) else { return false }
                        let bounds = view.bounds
                        let x = location.x - bounds.minX
                        let y = view.isFlipped ? location.y - bounds.minY : bounds.maxY - location.y
                        return self.closeAt(CGPoint(x: x, y: y))
                    }
                    return shouldClose ? nil : event
                }
            }
        }

        func stopMonitoring() {
            monitorLifecycle.stop { NSEvent.removeMonitor($0) }
            view = nil
        }
    }
}
