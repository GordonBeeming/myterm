import Foundation
@testable import MyTermRemote

typealias TestTab = AccountLayout.Tab

func tab(_ id: String, title: String? = nil, server: String = "s1") -> AccountLayout.Tab {
    AccountLayout.Tab(id: id, title: title ?? id, kind: .terminal, serverID: server)
}

/// A workspace with one group per entry, side by side.
func workspace(_ id: String, title: String? = nil, _ groups: [(String, [String])]) -> AccountLayout.Workspace {
    let ids = groups.map(\.0)
    let node: AccountLayout.Node = ids.count == 1 ? .group(ids[0]) : .split(
        id: "split-\(id)", axis: .horizontal, weights: ids.map { _ in 1 / Double(ids.count) },
        children: ids.map { .group($0) })
    return AccountLayout.Workspace(id: id, title: title ?? id, layout: node, groups: groups.map { group in
        AccountLayout.Group(id: group.0, tabs: group.1.map { tab($0) })
    })
}

func layout(_ workspaces: AccountLayout.Workspace...) -> AccountLayout { AccountLayout(workspaces: workspaces) }

extension AccountLayout {
    /// "w1:g1[a,b] g2[c]; w2:g3[d]"
    var shape: String {
        workspaces.map { workspace in
            workspace.id + ":" + workspace.groups.map { group in
                group.id + "[" + group.tabs.map(\.id).joined(separator: ",") + "]"
            }.joined(separator: " ")
        }.joined(separator: "; ")
    }

    mutating func editTabs(_ workspace: Int, _ group: Int, _ change: (inout [AccountLayout.Tab]) -> Void) {
        change(&workspaces[workspace].groups[group].tabs)
    }
}
