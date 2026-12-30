import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

/// The selected Mac's authoritative projection, with no second client-side attention engine.
struct CompanionSessionNavigationView: View {
    let scene: SceneModel
    let inbox: Bool
    var didOpen: () -> Void = {}
    @State private var query = ""
    @AppStorage(SessionInboxSection.settingKey) private var groupsByStatus = false

    private var items: [SessionNavigationItem] {
        guard let projection = scene.projection else { return [] }
        return SessionNavigationItem.items(in: projection, query: query, prioritizeAttention: inbox,
                                           recentTabIDs: scene.recentSessionTabIDs)
            .filter { !inbox || $0.tab.kind != .browser }
            .filter { !inbox || !scene.isInboxRowDismissed($0.tab) }
    }

    var body: some View {
        if inbox {
            sessionList.searchable(text: $query, prompt: "Search inbox")
        } else {
            sessionList
        }
    }

    private var supportingText: Color { Color(uiColor: .label).opacity(0.82) }

    private var sessionList: some View {
        List {
            if !inbox {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(supportingText)
                        .accessibilityHidden(true)
                    TextField("Search tabs", text: $query,
                              prompt: Text("Search tabs").foregroundStyle(supportingText))
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .accessibilityIdentifier("quick-jump-search")
                }
            }
            if scene.connectionPhase != .online {
                Section {
                    Label("\(scene.connectionPhase.title(deviceOffline: DeviceNetworkMonitor.shared.isOffline)) · Last received list",
                          systemImage: "network.slash")
                        .font(.footnote).foregroundStyle(supportingText)
                }
            } else if !scene.hasFreshProjection {
                Section {
                    Label("Showing the last received list", systemImage: "clock.arrow.circlepath")
                        .font(.footnote).foregroundStyle(supportingText)
                }
            }
            if inbox && groupsByStatus && !items.isEmpty {
                ForEach(SessionInboxSection.group(items), id: \.section) { group in
                    Section(group.section.title) {
                        ForEach(group.items) { item in row(item) }
                    }
                }
            } else {
                Section {
                    ForEach(items) { item in row(item) }
                    if items.isEmpty {
                        ContentUnavailableView(inbox ? "Inbox empty" : "No matching tabs",
                                               systemImage: inbox ? "tray" : "magnifyingglass")
                    }
                } header: {
                    if inbox && !items.isEmpty {
                        let count = items.filter(isUnread).count
                        Text(count == 0 ? "Recent" : "\(count) unread")
                    }
                }
            }
        }
        .accessibilityIdentifier(inbox ? "session-inbox" : "session-quick-jump")
    }

    private func row(_ item: SessionNavigationItem) -> some View {
        Button {
            Task { await open(item) }
        } label: {
            HStack {
                if inbox {
                    // Unread, the way Messages shows it: the dot goes once the row is opened.
                    Circle().fill(isUnread(item) ? Color.blue : Color.clear)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                }
                Image(systemName: item.tab.agentActivity == .awaitingInput ? "questionmark.circle" :
                        item.tab.kind.companionSymbol)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(inbox ? item.workspaceTitle : item.tab.title).foregroundStyle(.primary)
                        .fontWeight(inbox && isUnread(item) ? .semibold : .regular)
                    if inbox {
                        Text([item.tab.title, item.tab.workingDirectory?.lastPathComponent]
                            .compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(supportingText).lineLimit(1)
                    } else {
                        Text(item.subtitle).font(.caption).foregroundStyle(supportingText).lineLimit(1)
                    }
                    if inbox, item.tab.agentActivity == .working, let line = item.tab.agentStatusLine {
                        MarqueeText(line)
                            .font(.caption).foregroundStyle(supportingText)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(.quaternary, in: Capsule())
                            .accessibilityIdentifier("session-status-line-\(item.id.rawValue)")
                    }
                }
                Spacer()
                if inbox && groupsByStatus, let date = item.tab.agentLastChangeDate ?? item.tab.agentActivityDate {
                    TimelineView(.everyMinute) { context in
                        Text(SessionInboxSection.age(since: date, now: context.date))
                            .font(.caption).foregroundStyle(supportingText).monospacedDigit()
                    }
                } else if inbox, let status = status(for: item.tab.agentActivity) {
                    Text(status).font(.caption).foregroundStyle(supportingText)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("session-destination-\(item.id.rawValue)")
        .accessibilityValue(inbox && isUnread(item) ? "Unread" : "")
        .accessibilityActions {
            if inbox {
                Button("Dismiss") { dismiss(item) }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if inbox {
                Button("Dismiss", systemImage: "xmark", role: .destructive) {
                    dismiss(item)
                }
                .accessibilityIdentifier("session-dismiss-\(item.id.rawValue)")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if inbox && isUnread(item) {
                Button("Mark read", systemImage: "envelope.open") {
                    Task { await markRead(item) }
                }
                .tint(.blue)
                .accessibilityIdentifier("session-mark-read-\(item.id.rawValue)")
            }
        }
    }

    /// The dot carries finished and unanswered work, so only states it cannot show get text.
    private func status(for activity: AgentActivity?) -> String? {
        activity == .working ? "Working" : nil
    }

    private func isUnread(_ item: SessionNavigationItem) -> Bool {
        item.tab.agentActivity?.needsAttention == true &&
            !scene.isInboxRowRead(item.tab)
    }

    private func dismiss(_ item: SessionNavigationItem) {
        scene.dismissInboxRow(item.tab)
        Task { await markRead(item) }
    }

    private func open(_ item: SessionNavigationItem) async {
        guard let connection = scene.selectedConnectionID else { return }
        await scene.setSecondaryTerminal(nil)
        guard scene.selectedConnectionID == connection else { return }
        scene.navigateToWorkspace(item.workspaceID.rawValue)
        switch item.tab.kind {
        case .terminal:
            guard let sessionID = item.tab.terminalSessionID else { return }
            scene.path = [.terminal(TerminalRoute(connectionID: connection,
                workspaceID: item.workspaceID.rawValue, groupID: item.groupID.rawValue,
                tabID: item.id.rawValue, sessionID: sessionID.rawValue, title: item.tab.title))]
        case .browser:
            scene.path = [.browser(BrowserRoute(connectionID: connection,
                workspaceID: item.workspaceID.rawValue, groupID: item.groupID.rawValue,
                tabID: item.id.rawValue, title: item.tab.title, url: item.tab.browserURL))]
        case .conversation:
            guard let route = scene.conversationRoute(for: item.tab, groupID: item.groupID,
                                                      workspaceID: item.workspaceID) else { return }
            scene.path = [.conversation(route)]
        }
        didOpen()
        await markRead(item)
    }

    /// Read clears finished work, while the host retains an unanswered question. The dot goes
    /// at once. If the host does not take the read, the dot comes back, so a finished tab does
    /// not look read here while the host still has it unread.
    private func markRead(_ item: SessionNavigationItem) async {
        guard let connection = scene.selectedConnectionID else { return }
        scene.markInboxRowRead(item.tab)
        guard scene.connectionPhase == .online else {
            scene.clearInboxRowRead(item.tab, connection: connection)
            return
        }
        do {
            _ = try await scene.command(.markRead, metadata: MessageMetadata(hostID: connection.hostID,
                sessionID: item.tab.terminalSessionID?.rawValue,
                workspaceID: item.workspaceID.rawValue, groupID: item.groupID.rawValue,
                tabID: item.id.rawValue),
                payload: JSONEncoder().encode(RemoteEmptyPayload()))
        } catch {
            scene.clearInboxRowRead(item.tab, connection: connection)
            scene.errorMessage = "Could not mark the tab read: \(error.localizedDescription)"
        }
    }
}
