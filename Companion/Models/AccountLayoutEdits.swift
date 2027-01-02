import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote

extension String {
    /// Layout ids are strings. The views key their state on UUIDs, so an id that is not one gets a
    /// stable UUID derived from it and every client resolves the same value.
    var accountUUID: UUID {
        if let uuid = UUID(uuidString: self) { return uuid }
        let bytes = Array(SHA256.hash(data: Data(utf8)).prefix(16))
        return bytes.withUnsafeBytes { raw in
            UUID(uuid: raw.load(as: uuid_t.self))
        }
    }
}

enum AccountLayoutEditError: Error, LocalizedError, Equatable {
    case missing

    var errorDescription: String? { "That item was changed on another device. Try again." }
}

/// Every change this device makes to the account's workspaces. Each one is applied to the latest
/// copy, so it names what it changes by id and fails if that has gone.
extension AccountLayout {
    var orderedWorkspaces: [Workspace] {
        workspaces.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    var orderedFolders: [Folder] {
        folders.sorted { ($0.order, $0.id) < ($1.order, $1.id) }
    }

    func tab(_ id: UUID) -> Tab? {
        workspaces.lazy.flatMap(\.groups).flatMap(\.tabs).first { $0.id.accountUUID == id }
    }

    private func workspaceIndex(_ id: UUID) throws -> Int {
        guard let index = workspaces.firstIndex(where: { $0.id.accountUUID == id }) else {
            throw AccountLayoutEditError.missing
        }
        return index
    }

    private func groupIndex(_ id: UUID, in workspace: Int) throws -> Int {
        guard let index = workspaces[workspace].groups.firstIndex(where: { $0.id.accountUUID == id }) else {
            throw AccountLayoutEditError.missing
        }
        return index
    }

    private func tabPosition(_ id: UUID) throws -> (workspace: Int, group: Int, tab: Int) {
        for (workspace, item) in workspaces.enumerated() {
            for (group, value) in item.groups.enumerated() {
                if let tab = value.tabs.firstIndex(where: { $0.id.accountUUID == id }) {
                    return (workspace, group, tab)
                }
            }
        }
        throw AccountLayoutEditError.missing
    }

    // MARK: Workspaces and folders

    mutating func addWorkspace(id: String, groupID: String, title: String, folderID: UUID?) throws {
        var folder: String?
        if let folderID {
            guard let match = folders.first(where: { $0.id.accountUUID == folderID }) else {
                throw AccountLayoutEditError.missing
            }
            folder = match.id
        }
        workspaces.append(Workspace(id: id, title: title, folderID: folder,
                                    order: (workspaces.map(\.order).max() ?? 0) + 1,
                                    layout: .group(groupID), groups: [Group(id: groupID, tabs: [])],
                                    mobileBrowserFallback: true))
    }

    mutating func updateWorkspace(_ id: UUID, _ change: (inout Workspace) -> Void) throws {
        let index = try workspaceIndex(id)
        change(&workspaces[index])
    }

    mutating func removeWorkspace(_ id: UUID) throws {
        workspaces.remove(at: try workspaceIndex(id))
    }

    mutating func moveWorkspace(_ id: UUID, toFolder folderID: UUID?) throws {
        let index = try workspaceIndex(id)
        guard let folderID else {
            workspaces[index].folderID = nil
            return
        }
        guard let folder = folders.first(where: { $0.id.accountUUID == folderID }) else {
            throw AccountLayoutEditError.missing
        }
        workspaces[index].folderID = folder.id
    }

    /// Places the workspace before `target`, or last.
    mutating func reorderWorkspace(_ id: UUID, before target: UUID?) throws {
        let moving = workspaces[try workspaceIndex(id)]
        var ordered = orderedWorkspaces.filter { $0.id != moving.id }
        if let target {
            guard let index = ordered.firstIndex(where: { $0.id.accountUUID == target }) else {
                throw AccountLayoutEditError.missing
            }
            ordered.insert(moving, at: index)
        } else {
            ordered.append(moving)
        }
        for (order, item) in ordered.enumerated() {
            workspaces[try workspaceIndex(item.id.accountUUID)].order = Double(order)
        }
    }

    mutating func addFolder(id: String, title: String, color: String) {
        folders.append(Folder(id: id, title: title, color: color, order: (folders.map(\.order).max() ?? 0) + 1))
    }

    mutating func updateFolder(_ id: UUID, _ change: (inout Folder) -> Void) throws {
        guard let index = folders.firstIndex(where: { $0.id.accountUUID == id }) else {
            throw AccountLayoutEditError.missing
        }
        change(&folders[index])
    }

    /// Its workspaces stay, at the top level.
    mutating func removeFolder(_ id: UUID) throws {
        guard let index = folders.firstIndex(where: { $0.id.accountUUID == id }) else {
            throw AccountLayoutEditError.missing
        }
        let removed = folders.remove(at: index)
        for position in workspaces.indices where workspaces[position].folderID == removed.id {
            workspaces[position].folderID = nil
        }
    }

    mutating func reorderFolder(_ id: UUID, before target: UUID?) throws {
        var ordered = orderedFolders
        guard let index = ordered.firstIndex(where: { $0.id.accountUUID == id }) else {
            throw AccountLayoutEditError.missing
        }
        let moved = ordered.remove(at: index)
        let destination = target.flatMap { target in
            ordered.firstIndex { $0.id.accountUUID == target }
        } ?? ordered.count
        ordered.insert(moved, at: destination)
        for position in ordered.indices { ordered[position].order = .init(position + 1) }
        folders = ordered
    }

    // MARK: Tabs and panes

    mutating func addTab(_ tab: Tab, workspaceID: UUID, groupID: UUID) throws {
        let workspace = try workspaceIndex(workspaceID)
        let group = try groupIndex(groupID, in: workspace)
        workspaces[workspace].groups[group].tabs.append(tab)
    }

    mutating func updateTab(_ id: UUID, _ change: (inout Tab) -> Void) throws {
        let position = try tabPosition(id)
        change(&workspaces[position.workspace].groups[position.group].tabs[position.tab])
    }

    @discardableResult
    mutating func removeTab(_ id: UUID) throws -> Tab {
        let position = try tabPosition(id)
        let tab = workspaces[position.workspace].groups[position.group].tabs.remove(at: position.tab)
        pruneGroup(at: position.group, in: position.workspace)
        return tab
    }

    mutating func reorderTab(_ id: UUID, to index: Int) throws {
        let position = try tabPosition(id)
        let tab = workspaces[position.workspace].groups[position.group].tabs.remove(at: position.tab)
        let count = workspaces[position.workspace].groups[position.group].tabs.count
        workspaces[position.workspace].groups[position.group].tabs.insert(tab, at: min(max(index, 0), count))
    }

    mutating func moveTab(_ id: UUID, toGroup groupID: UUID) throws {
        let position = try tabPosition(id)
        let destination = try groupIndex(groupID, in: position.workspace)
        guard destination != position.group else { return }
        let tab = workspaces[position.workspace].groups[position.group].tabs.remove(at: position.tab)
        workspaces[position.workspace].groups[destination].tabs.append(tab)
        pruneGroup(at: position.group, in: position.workspace)
    }

    /// Moves the tab into a new pane on `edge` of the pane `targetGroupID`.
    mutating func splitTab(_ id: UUID, beside targetGroupID: UUID, edge: PaneEdge,
                           newGroupID: String, splitID: String) throws {
        let position = try tabPosition(id)
        let target = workspaces[position.workspace].groups[try groupIndex(targetGroupID, in: position.workspace)].id
        let source = workspaces[position.workspace].groups[position.group]
        // Splitting a pane's only tab off itself would leave the same single pane.
        guard source.id != target || source.tabs.count > 1 else { return }
        let tab = workspaces[position.workspace].groups[position.group].tabs.remove(at: position.tab)
        workspaces[position.workspace].groups.append(Group(id: newGroupID, tabs: [tab]))
        let leading = edge == .left || edge == .top
        workspaces[position.workspace].layout = workspaces[position.workspace].layout.splitting(
            target, axis: edge.orientation == .horizontal ? .horizontal : .vertical,
            adding: newGroupID, leading: leading, splitID: splitID)
        pruneGroup(at: position.group, in: position.workspace)
    }

    /// An empty pane goes, unless it is the workspace's last one.
    private mutating func pruneGroup(at group: Int, in workspace: Int) {
        let value = workspaces[workspace].groups[group]
        guard value.tabs.isEmpty, workspaces[workspace].groups.count > 1,
              let layout = workspaces[workspace].layout.removing(value.id) else { return }
        workspaces[workspace].groups.remove(at: group)
        workspaces[workspace].layout = layout
    }

    // MARK: Snippets

    mutating func upsertSnippet(_ snippet: TerminalSnippet) {
        let value = Snippet(id: snippet.id.uuidString, title: snippet.title, text: snippet.text,
                            kind: snippet.kind.rawValue, workspaceID: snippet.workspaceID?.uuidString)
        if let index = snippets.firstIndex(where: { $0.id.accountUUID == snippet.id }) {
            var replacement = value
            replacement.id = snippets[index].id
            replacement.unknownFields = snippets[index].unknownFields
            snippets[index] = replacement
        } else {
            snippets.append(value)
        }
    }

    mutating func removeSnippet(_ id: UUID) {
        snippets.removeAll { $0.id.accountUUID == id }
    }
}

extension AccountLayout.Node {
    func splitting(_ groupID: String, axis: AccountLayout.Axis, adding newGroupID: String,
                   leading: Bool, splitID: String) -> AccountLayout.Node {
        switch self {
        case .group(let id):
            guard id == groupID else { return self }
            let children: [AccountLayout.Node] = leading
                ? [.group(newGroupID), self] : [self, .group(newGroupID)]
            return .split(id: splitID, axis: axis, weights: [0.5, 0.5], children: children)
        case .split(let id, let existing, let weights, let children):
            return .split(id: id, axis: existing, weights: weights, children: children.map {
                $0.splitting(groupID, axis: axis, adding: newGroupID, leading: leading, splitID: splitID)
            })
        }
    }

    /// nil when nothing is left. A split with one child is replaced by that child.
    func removing(_ groupID: String) -> AccountLayout.Node? {
        switch self {
        case .group(let id):
            return id == groupID ? nil : self
        case .split(let id, let axis, let weights, let children):
            var keptChildren: [AccountLayout.Node] = []
            var keptWeights: [Double] = []
            for (index, child) in children.enumerated() {
                guard let kept = child.removing(groupID) else { continue }
                keptChildren.append(kept)
                keptWeights.append(index < weights.count ? weights[index] : 1)
            }
            if keptChildren.count <= 1 { return keptChildren.first }
            return .split(id: id, axis: axis, weights: keptWeights, children: keptChildren)
        }
    }
}
