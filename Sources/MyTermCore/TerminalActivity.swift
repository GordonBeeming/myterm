import Foundation

/// When each terminal was last in use, so a relaunch can start the terminals the user cares about first.
///
/// The local terminal server caps how many shells it runs. A relaunch that starts tabs in sidebar
/// order fills that cap with whatever sits highest in the sidebar, which is usually the oldest
/// work, and the newest tabs are the ones refused. Starting the most recent terminals first means
/// the tabs left without a shell are the ones the user is most likely finished with.
///
/// Kept beside the workspace state rather than in it: a time stamp changes on every tab switch, and
/// in the workspace tree it would make SwiftUI compare and the store encode the whole file each time.
public struct TerminalActivity: Codable, Equatable, Sendable {
    /// Repeated activity inside this window does not move a time stamp, so busy agents do not
    /// cause a file write for every report.
    public static let recordingInterval: TimeInterval = 60

    public private(set) var lastActive: [TerminalSessionID: Date]

    public init(lastActive: [TerminalSessionID: Date] = [:]) {
        self.lastActive = lastActive
    }

    /// Stamp a terminal as used at `date`. Returns whether the stamp moved and is worth saving.
    @discardableResult
    public mutating func record(_ sessionID: TerminalSessionID, at date: Date) -> Bool {
        if let previous = lastActive[sessionID], date.timeIntervalSince(previous) < Self.recordingInterval {
            return false
        }
        lastActive[sessionID] = date
        return true
    }

    /// Drop the stamps of terminals that no longer exist.
    public mutating func retain(only sessionIDs: Set<TerminalSessionID>) {
        lastActive = lastActive.filter { sessionIDs.contains($0.key) }
    }

    public struct Entry: Equatable, Sendable {
        public let workspaceID: WorkspaceID
        public let tabGroupID: TabGroupID
        public let tabID: TabID
        public let session: TerminalSession
    }

    /// The order a relaunch starts terminals in.
    ///
    /// 1. The selected workspace, with the tab in front of the user first.
    /// 2. Every other terminal, most recently used first.
    /// 3. Terminals with no stamp, lowest workspace in the sidebar first, because new workspaces
    ///    are added at the bottom. Inside one workspace, tabs keep their layout order.
    public func restoreOrder(of workspaces: [Workspace], selectedWorkspaceID: WorkspaceID?) -> [Entry] {
        struct Candidate {
            let entry: Entry
            let rank: Int
            let lastActive: Date?
            let workspaceIndex: Int
            let tabIndex: Int
        }
        var candidates: [Candidate] = []
        for (workspaceIndex, workspace) in workspaces.enumerated() {
            let isSelectedWorkspace = workspace.id == selectedWorkspaceID
            var tabIndex = 0
            for group in workspace.orderedGroups {
                for tab in group.tabs {
                    defer { tabIndex += 1 }
                    guard let session = tab.terminalSession else { continue }
                    let rank: Int
                    if isSelectedWorkspace {
                        rank = tab.id == workspace.selectedTabID ? 0 : 1
                    } else {
                        rank = 2
                    }
                    candidates.append(Candidate(
                        entry: Entry(workspaceID: workspace.id, tabGroupID: group.id, tabID: tab.id, session: session),
                        rank: rank,
                        lastActive: lastActive[session.id],
                        workspaceIndex: workspaceIndex,
                        tabIndex: tabIndex
                    ))
                }
            }
        }
        return candidates.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            switch (lhs.lastActive, rhs.lastActive) {
            case let (left?, right?) where left != right:
                return left > right
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            default:
                break
            }
            if lhs.workspaceIndex != rhs.workspaceIndex { return lhs.workspaceIndex > rhs.workspaceIndex }
            return lhs.tabIndex < rhs.tabIndex
        }.map(\.entry)
    }
}
