import MyTermCore
import MyTermUI
import SwiftUI

/// The session inbox in place of the workspace list, the way the Companion shows it. Opening a row
/// keeps the inbox in place, so the next session is one click away.
struct SidebarInboxView: View {
    let model: AppModel
    @AppStorage(SessionInboxSection.settingKey) private var groupsByStatus = false

    private var items: [SessionNavigationItem] {
        SessionNavigationItem.items(in: model.companionWorkspaceProjection(), prioritizeAttention: true,
                                    recentTabIDs: model.recentSessionTabIDs)
            .filter { $0.tab.kind == .terminal }
    }

    private var activeTabID: TabID? {
        let workspace = model.selectedWorkspace
        return workspace.orderedGroups.first { $0.id == workspace.focusedTabGroupID }?.selectedTabID
    }

    var body: some View {
        // One projection per render, shared by every row.
        let items = items
        let activeTabID = activeTabID
        List {
            if items.isEmpty {
                ContentUnavailableView("No terminal sessions", systemImage: "tray")
            } else if groupsByStatus {
                ForEach(SessionInboxSection.group(items), id: \.section) { group in
                    Section(group.section.title) {
                        ForEach(group.items) { row($0, isActive: $0.id == activeTabID) }
                    }
                }
            } else {
                ForEach(items) { row($0, isActive: $0.id == activeTabID) }
            }
        }
        .listStyle(.sidebar)
        // Rows slide to their new place, so the user can see what moved.
        .animation(.snappy, value: SessionInboxSection.layout(of: items, grouped: groupsByStatus))
        .accessibilityIdentifier("sidebar-session-inbox")
    }

    private func row(_ item: SessionNavigationItem, isActive: Bool) -> some View {
        let activity = item.tab.agentActivity
        let needsAttention = activity?.needsAttention == true
        return Button {
            model.revealTab(item.id, in: item.workspaceID)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: activity == .awaitingInput ? "questionmark.circle" : "terminal")
                    .frame(width: 18)
                    .overlay(alignment: .topTrailing) {
                        if needsAttention {
                            Circle().fill(Color.blue).frame(width: 7, height: 7).offset(x: 3, y: -2)
                        }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(item.tab.title).lineLimit(1)
                            .fontWeight(needsAttention ? .semibold : .regular)
                        Spacer(minLength: 4)
                        if let date = item.tab.agentLastChangeDate ?? item.tab.agentActivityDate {
                            TimelineView(.everyMinute) { context in
                                Text(SessionInboxSection.age(since: date, now: context.date))
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    Text([item.workspaceTitle, item.tab.workingDirectory?.lastPathComponent]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if activity == .working, let line = item.tab.agentStatusLine {
                        MarqueeText(line)
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                }
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isActive ? Color.primary.opacity(0.1) : Color.clear)
        .accessibilityValue(needsAttention ? "Needs attention" : "")
        .accessibilityIdentifier("sidebar-inbox-\(item.id.rawValue)")
    }
}
