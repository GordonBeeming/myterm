import Foundation

/// A stable destination shared by search and the attention inbox. Titles and pane ownership
/// come from the current projection, so renaming or moving a tab does not create a second row.
public struct SessionNavigationItem: Identifiable, Equatable, Sendable {
    public var id: TabID { tab.id }
    public let workspaceID: WorkspaceID
    public let groupID: TabGroupID
    public let workspaceTitle: String
    public let folderTitle: String
    /// Membership before tab or query filtering, including workspaces with no tabs.
    public let folderWorkspaceCount: Int
    public let tab: RemoteTabProjection

    /// Undecorated search context, so a changing badge cannot change which destinations match.
    public var subtitle: String {
        subtitle(folder: folderTitle)
    }

    /// Count decoration belongs only to rendered labels, separate from the searchable context.
    public var subtitleWithFolderCount: String {
        let folder = folderTitle.isEmpty ? "" : "\(folderTitle) (\(folderWorkspaceCount))"
        return subtitle(folder: folder)
    }

    /// Names the unit rather than leaving VoiceOver to announce an unexplained number.
    public var accessibleSubtitle: String {
        let folder = folderTitle.isEmpty ? "" : "\(folderTitle), workspaces: \(folderWorkspaceCount)"
        return subtitle(folder: folder)
    }

    /// Keeps workspace and path context identical across search, visual and spoken labels.
    private func subtitle(folder: String) -> String {
        [folder, workspaceTitle, tab.workingDirectory?.path ?? tab.browserURL?.absoluteString ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Derives totals from the complete projection before selecting and ordering destinations.
    public static func items(in projection: RemoteWorkspaceProjection, query: String = "",
                             attentionOnly: Bool = false, prioritizeAttention: Bool = true,
                             recentTabIDs: [TabID] = []) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let folderCounts = Dictionary(grouping: projection.workspaces, by: \.folderID).mapValues(\.count)
        return projection.workspaces.flatMap { workspace in
            let folder = projection.folders.first { $0.id == workspace.folderID }?.title ?? ""
            return workspace.groups.flatMap { group in
                group.tabs.map { tab in
                    Self(workspaceID: workspace.id, groupID: group.id,
                         workspaceTitle: workspace.title, folderTitle: folder,
                         folderWorkspaceCount: folderCounts[workspace.folderID] ?? 0, tab: tab)
                }
            }
        }.filter { item in
            (!attentionOnly || item.tab.agentActivity?.needsAttention == true) &&
                words.allSatisfy { word in
                    (item.tab.title + " " + item.subtitle).localizedCaseInsensitiveContains(word)
                }
        }.sorted { lhs, rhs in
            // The agent's status, not the read state, so opening a row never moves it.
            let lhsAttention = lhs.tab.inboxStatus?.needsAttention == true
            let rhsAttention = rhs.tab.inboxStatus?.needsAttention == true
            if lhsAttention != rhsAttention { return lhsAttention }
            if !prioritizeAttention {
                // Only an empty quick-jump query uses actual navigation history. Unvisited tabs
                // keep the host's existing workspace/pane order rather than inventing recency.
                guard words.isEmpty else { return false }
                let lhsRecent = recentTabIDs.firstIndex(of: lhs.id) ?? Int.max
                let rhsRecent = recentTabIDs.firstIndex(of: rhs.id) ?? Int.max
                return lhsRecent < rhsRecent
            }
            let lhsDate = lhs.tab.agentActivityDate ?? .distantPast
            let rhsDate = rhs.tab.agentActivityDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            return lhs.tab.title.localizedStandardCompare(rhs.tab.title) == .orderedAscending
        }
    }
}

/// The status groups an inbox can show. An agent that asks a question is not working, so it
/// is in Done, where its attention marker keeps it distinct.
public enum SessionInboxSection: String, CaseIterable, Identifiable, Sendable {
    case working
    case done

    public static let settingKey = "groupsInboxByStatus"
    /// The Mac setting that shows the inbox in place of the workspace list.
    public static let sidebarSettingKey = "showsInboxInSidebar"

    public var id: Self { self }

    public var title: String {
        switch self {
        case .working: "Working"
        case .done: "Done"
        }
    }

    public init(_ activity: AgentActivity?) {
        self = activity == .working ? .working : .done
    }

    /// A short age for a row, such as "now", "4m", "2h" or "3d".
    public static func age(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86400: return "\(seconds / 3600)h"
        default: return "\(seconds / 86400)d"
        }
    }

    /// Which rows sit where, so a view can animate a move. A status change can move a row between
    /// groups without changing the flat order, so the groups are part of the value.
    public static func layout(of items: [SessionNavigationItem], grouped: Bool) -> [[TabID]] {
        grouped ? group(items).map { $0.items.map(\.id) } : [items.map(\.id)]
    }

    /// Keeps the given order inside each group and leaves out empty groups.
    public static func group(_ items: [SessionNavigationItem]) -> [(section: Self, items: [SessionNavigationItem])] {
        allCases.compactMap { section in
            let members = items.filter { Self($0.tab.inboxStatus) == section }
            return members.isEmpty ? nil : (section, members)
        }
    }
}
