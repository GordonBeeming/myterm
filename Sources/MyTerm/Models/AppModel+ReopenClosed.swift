import Foundation
import MyTermCore

/// A tab or workspace that closed, with enough of its place kept to put it back.
enum ClosedItem: Equatable, Identifiable {
    /// `index` is the tab's old position in its group.
    case tab(workspaceID: WorkspaceID, tabGroupID: TabGroupID, index: Int, tab: Tab)
    /// `index` is the workspace's old position in the store's list.
    case workspace(Workspace, index: Int)

    var id: AnyHashable {
        switch self {
        case .tab(_, _, _, let tab): tab.id
        case .workspace(let workspace, _): workspace.id
        }
    }

    /// The verb Undo reports, as in "Undo Close Tab".
    var actionName: String {
        switch self {
        case .tab: "Close Tab"
        case .workspace: "Close Workspace"
        }
    }

    var reopenCommandTitle: String {
        switch self {
        case .tab: "Reopen Closed Tab"
        case .workspace: "Reopen Closed Workspace"
        }
    }
}

extension AppModel {
    /// How many closes Undo keeps. Each entry holds a full workspace or tab value, so the cap
    /// bounds memory as much as it bounds the menu's reach into the past.
    static let reopenableClosedItemLimit = 25

    /// The Mac setting that lets Undo and Reopen Closed Tab bring back a closed tab or workspace.
    /// Off by default. While it is off, a close is not remembered and ⌘Z in a terminal does nothing.
    static let reopenClosedItemsSettingKey = "reopensClosedTabs"

    var reopensClosedItems: Bool {
        UserDefaults.standard.bool(forKey: Self.reopenClosedItemsSettingKey)
    }

    var canReopenClosedItem: Bool { !reopenableClosedItems.isEmpty }

    var reopenClosedItemCommandTitle: String {
        reopenableClosedItems.last?.reopenCommandTitle ?? "Reopen Closed Tab"
    }

    /// Reopens the most recently closed tab or workspace, the same step Edit > Undo takes.
    func reopenClosedItem() {
        guard closeUndoManager.canUndo else { return }
        closeUndoManager.undo()
    }

    func rememberClosed(_ item: ClosedItem) {
        guard reopensClosedItems else { return }
        reopenableClosedItems.append(item)
        if reopenableClosedItems.count > Self.reopenableClosedItemLimit {
            reopenableClosedItems.removeFirst(reopenableClosedItems.count - Self.reopenableClosedItemLimit)
        }
        closeUndoManager.beginUndoGrouping()
        closeUndoManager.registerUndo(withTarget: self) { model in
            model.reopen(item)
        }
        closeUndoManager.setActionName(item.actionName)
        closeUndoManager.endUndoGrouping()
    }

    private func reopen(_ item: ClosedItem) {
        reopenableClosedItems.removeAll { $0 == item }
        cancelPaneTabDrag()
        switch item {
        case .workspace(let workspace, let index):
            var reinserted = false
            perform {
                try store.reinsertWorkspace(workspace, at: index)
                reinserted = true
            }
            guard reinserted else { return }
            maximizedTabGroupID = nil
            selectWorkspace(workspace.id)
        case .tab(let workspaceID, let tabGroupID, let index, let tab):
            // The tab goes back where it was. If its group or workspace has gone since, it joins the
            // focused group of the workspace that is left, which is where a new tab would open.
            let workspace = store.workspaces.first(where: { $0.id == workspaceID }) ?? store.selectedWorkspace
            let group = workspace.group(id: tabGroupID) ?? workspace.focusedTabGroup
            guard let group else {
                errorDescription = AppModelError.workspaceUnavailable(workspace.id).localizedDescription
                return
            }
            let placement = group.id == tabGroupID ? index : group.tabs.count
            var reinserted = false
            perform {
                try store.reinsertTab(tab, into: workspace.id, tabGroupID: group.id, at: placement)
                reinserted = true
            }
            guard reinserted else { return }
            if workspace.id == store.selectedWorkspaceID {
                restoreRuntimeObjects(in: store.selectedWorkspace)
            } else {
                selectWorkspace(workspace.id)
            }
            selectTab(tab.id, in: group.id)
        }
    }
}
