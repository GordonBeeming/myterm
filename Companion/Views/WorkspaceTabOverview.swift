import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

struct WorkspaceTabOverview: View {
    let scene: SceneModel
    let workspace: RemoteWorkspaceItem
    let selection: TabID?
    let terminalRoute: (RemoteTabProjection, RemoteTabGroupProjection) -> TerminalRoute?
    let onSelect: (RemoteTabProjection, RemoteTabGroupProjection) -> Void
    let onCreate: (RemoteTabKind, RemoteTabGroupProjection, String) async throws -> Void
    let onOpenConversation: (ConversationSummary, String, RemoteTabGroupProjection) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var operationInFlight = false
    @State private var closeRequest: CloseRequest?
    @State private var terminalActions: TerminalRoute?
    @State private var errorMessage: String?
    @State private var choosesConversationFor: ConversationTarget?
    @State private var newTab: NewTabRequest?
    @State private var conversationServers: [CompanionConversationServer] = []
    @AppStorage(CompanionConversationServer.settingKey)
    private var usesConversations = CompanionConversationServer.settingDefault

    private struct ConversationTarget: Identifiable {
        let server: CompanionConversationServer
        let group: RemoteTabGroupProjection
        var id: String { "\(server.serverID)|\(group.id.rawValue)" }
    }

    private struct CloseRequest {
        let tab: RemoteTabProjection
        var running: [String]?
    }

    private func columns(for group: RemoteTabGroupProjection) -> [GridItem] {
        if dynamicTypeSize.isAccessibilitySize { return [GridItem(.flexible())] }
        if horizontalSizeClass == .regular {
            return Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                         count: max(1, min(group.tabs.count, 4)))
        }
        return [GridItem(.adaptive(minimum: 145, maximum: 260), spacing: 12, alignment: .top)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 20) {
                    ForEach(Array(workspace.groups.enumerated()), id: \.element.id) { index, group in
                        paneSection(index: index, group: group)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .accessibilityIdentifier("workspace-tab-overview")
            .navigationTitle(workspace.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                        .accessibilityIdentifier("dismiss-tab-overview")
                        .disabled(operationInFlight)
                }
            }
        }
        .presentationSizing(.page)
        .interactiveDismissDisabled(operationInFlight)
        .onChange(of: workspace.groups.contains { !$0.tabs.isEmpty }) { _, hasTabs in
            if !hasTabs { dismiss() }
        }
        .sheet(item: $choosesConversationFor) { target in
            OpenConversationSheet(server: target.server) { summary in
                onOpenConversation(summary, target.server.serverID, target.group)
                dismiss()
            }
        }
        .serverChooser($newTab, account: scene.account) { request, serverID in
            guard let group = workspace.groups.first(where: { $0.id == request.groupID }) else { return }
            Task { await create(request.kind, in: group, on: serverID) }
        }
        .task {
            conversationServers = scene.account?.servers.compactMap { scene.conversations(for: $0.id) } ?? []
        }
        .sheet(item: $terminalActions) { route in
            TerminalActionsView(scene: scene, route: route)
        }
        .alert("Close tab?", isPresented: Binding(
            get: { closeRequest != nil },
            set: { if !$0 { closeRequest = nil } }
        ), presenting: closeRequest) { request in
            Button(request.running == nil ? "Close tab" : "Close anyway", role: .destructive) {
                Task { await close(request) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            if let running = request.running {
                Text("These may still be running: \(running.joined(separator: ", ")). Closing stops them.")
            } else {
                Text(request.tab.title)
            }
        }
        .alert("MyTerm", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func paneSection(index: Int, group: RemoteTabGroupProjection) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Pane \(index + 1)")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: columns(for: group), spacing: 12) {
                ForEach(group.tabs, id: \.id) { tab in
                    tabCard(tab, in: group)
                }
            }
            NewTabBlock(paneNumber: index + 1,
                        offersConversation: usesConversations && scene.projection?.offersConversations == true,
                        isDisabled: operationInFlight) { kind in
                newTab = NewTabRequest(kind: kind, groupID: group.id, workspaceID: workspace.id)
            }
            // Listed for every server that answers, even with new conversations turned off.
            ForEach(conversationServers.filter { $0.listStatus == .live }, id: \.serverID) { server in
                Button(conversationServers.count > 1 ? "Open a conversation on \(server.name)" : "Open a conversation",
                       systemImage: "text.bubble") {
                    choosesConversationFor = ConversationTarget(server: server, group: group)
                }
                .frame(minHeight: 44)
                .accessibilityHint("Adds it to pane \(index + 1)")
                .disabled(operationInFlight)
            }
        }
    }

    private func tabCard(_ tab: RemoteTabProjection, in group: RemoteTabGroupProjection) -> some View {
        let route = terminalRoute(tab, group)
        let state = route.flatMap { scene.terminalPreviewState(for: $0) }
        let isSelected = selection == tab.id
        let close = {
            if !operationInFlight { closeRequest = CloseRequest(tab: tab) }
        }
        return Button {
            onSelect(tab, group)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                WorkspaceTabPreview(tab: tab, state: state)
                    .accessibilityHidden(true)
                HStack(spacing: 6) {
                    Image(systemName: tab.kind.companionSymbol)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(tab.title).lineLimit(2)
                        if let server = scene.paneServerLabel(forTab: tab.id) {
                            Text(server).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
            }
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(isSelected ? Color.accentColor : Color.secondary.opacity(0.25),
                                  lineWidth: isSelected ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityLabel([tab.title, scene.paneServerLabel(forTab: tab.id)].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("workspace-tab-card")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(operationInFlight)
        .accessibilityAction(named: "Close tab", close)
        .contextMenu {
            if let route {
                Button("Terminal actions", systemImage: "terminal") { terminalActions = route }
                if let state {
                    Menu("Text size", systemImage: "textformat.size") {
                        Button("Larger") { state.fontSize = min(28, state.fontSize + 1) }
                        Button("Smaller") { state.fontSize = max(8, state.fontSize - 1) }
                        Button("Reset") { state.fontSize = 13 }
                    }
                }
            }
            if tab.kind == .conversation, let workspace = scene.projection?.workspaces
                .first(where: { $0.groups.contains { $0.id == group.id } }) {
                TabMoveButtons(scene: scene, tabID: tab.id, group: group, groups: workspace.groups)
            }
            Button("Close tab", systemImage: "xmark", role: .destructive, action: close)
                .disabled(operationInFlight)
        }
        .simultaneousGesture(DragGesture(minimumDistance: 35).onEnded { value in
            if !operationInFlight, abs(value.translation.width) >= 80,
               abs(value.translation.width) > 2 * abs(value.translation.height) {
                close()
            }
        })
    }

    private func create(_ kind: RemoteTabKind, in group: RemoteTabGroupProjection, on serverID: String) async {
        guard !operationInFlight else { return }
        operationInFlight = true
        defer { operationInFlight = false }
        do {
            try await onCreate(kind, group, serverID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func close(_ request: CloseRequest) async {
        guard !operationInFlight else { return }
        operationInFlight = true
        defer { operationInFlight = false }
        do {
            // The first alert asked about closing the tab, not about stopping what runs in it.
            if case let .needsConfirmation(running) = try await scene.closeTab(request.tab.id,
                                                                             confirmed: request.running != nil) {
                closeRequest = CloseRequest(tab: request.tab, running: running)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct WorkspaceTabPreview: View {
    let tab: RemoteTabProjection
    let state: TerminalSurfaceState?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let preview = state?.keyInput?.getTerminal().tabPreviewText() ?? state?.lastPreviewText
            ZStack(alignment: .topLeading) {
                Color(white: 0.08)
                if tab.kind == .browser {
                    placeholder(tab.browserURL?.host() ?? "Browser tab", icon: tab.kind.companionSymbol)
                } else if let conversation = tab.conversation {
                    placeholder([ConversationWording.agentName(conversation.agent),
                                 URL(filePath: conversation.folder).lastPathComponent].joined(separator: " · "),
                                icon: tab.kind.companionSymbol)
                } else if let preview, !preview.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(preview.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                            Text(verbatim: line.isEmpty ? " " : line).lineLimit(1)
                        }
                    }
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.9))
                    .padding(9)
                } else {
                    placeholder("Preview unavailable", icon: "terminal")
                }
            }
        }
        .frame(height: 104)
        .clipped()
    }

    private func placeholder(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.caption)
            .foregroundStyle(Color.white.opacity(0.75))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 8)
    }
}
