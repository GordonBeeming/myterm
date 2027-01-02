import Foundation
import MyTermCore
import MyTermRemote

/// What this Mac's own server is called in the account.
struct AccountServerIdentity: Equatable, Sendable {
    var id: String
    var name: String
    var signingKey: String
}

/// Turns what the user did here into edits of the account copy, one item at a time.
///
/// Nothing is ever deleted for being absent: only an item that was here in `baseline` and is gone
/// from `current` is removed. A store that failed to load, or lost an item while loading, never
/// held it in its baseline, so it cannot delete it. Items and fields this version does not know
/// stay where they are.
struct AccountWorkspacePush: Sendable {
    var baseline: WorkspaceStoreSnapshot
    var current: WorkspaceStoreSnapshot
    var server: AccountServerIdentity
    /// Ids the account held when it was last read. One of these that is missing was deleted
    /// elsewhere, and a change to it here must not bring it back.
    var known: Set<UUID>
    /// Sessions this Mac's server holds for tabs whose session changed since it was last sent.
    var sessions: [UUID: UUID] = [:]
    /// Items only this Mac holds that the account should be given, without a change having been
    /// made to them.
    var uploads: Set<UUID> = []
    var baselineSnippets: [TerminalSnippet] = []
    var snippets: [TerminalSnippet] = []
    /// Removed here in an earlier run and not sent before it ended.
    var removals: Set<UUID> = []
    /// Tabs `baseline` holds that were already gone when this run started, with no removal made
    /// here. Being absent is not being closed, so the account keeps them.
    var missing: Set<UUID> = []

    func apply(to layout: inout AccountLayout) {
        publishServer(in: &layout)
        pushFolders(&layout)
        pushWorkspaces(&layout)
        pushSnippets(&layout)
        sendRemovals(&layout)
    }

    // MARK: Snippets

    private func pushSnippets(_ layout: inout AccountLayout) {
        let before = Dictionary(baselineSnippets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let deleted = Set(before.keys).subtracting(snippets.map(\.id))
        layout.snippets.removeAll { UUID(uuidString: $0.id).map(deleted.contains) ?? false }
        for snippet in snippets {
            let old = before[snippet.id]
            if let index = layout.snippets.firstIndex(where: { UUID(uuidString: $0.id) == snippet.id }) {
                // A kind this version reads as something else is only written when changed here.
                if let old, old.title != snippet.title { layout.snippets[index].title = snippet.title }
                if let old, old.text != snippet.text { layout.snippets[index].text = snippet.text }
                if let old, old.kind != snippet.kind { layout.snippets[index].kind = snippet.kind.rawValue }
                if let old, old.workspaceID != snippet.workspaceID {
                    layout.snippets[index].workspaceID = snippet.workspaceID?.uuidString
                }
            } else if uploads.contains(snippet.id) || (old != snippet && !known.contains(snippet.id)) {
                layout.snippets.append(.init(id: snippet.id.uuidString, title: snippet.title, text: snippet.text,
                                             kind: snippet.kind.rawValue,
                                             workspaceID: snippet.workspaceID?.uuidString))
            }
        }
    }

    // MARK: Removals

    private func sendRemovals(_ layout: inout AccountLayout) {
        // Something that is back, by undo, is not removed.
        let gone = removals.subtracting(AccountDeletionLog.items(of: current, snippets: snippets))
        guard !gone.isEmpty else { return }
        func isGone(_ id: String) -> Bool { UUID(uuidString: id).map(gone.contains) ?? false }
        layout.folders.removeAll { isGone($0.id) }
        layout.snippets.removeAll { isGone($0.id) }
        layout.workspaces.removeAll { isGone($0.id) }
        for index in layout.workspaces.indices {
            var workspace = layout.workspaces[index]
            guard workspace.groups.contains(where: { $0.tabs.contains { isGone($0.id) } }) else { continue }
            for group in workspace.groups.indices {
                workspace.groups[group].tabs.removeAll { isGone($0.id) }
            }
            workspace.groups.removeAll { $0.tabs.isEmpty }
            guard let node = Self.pruned(workspace.layout, keeping: Set(workspace.groups.map(\.id))) else { continue }
            workspace.layout = node
            layout.workspaces[index] = workspace
        }
    }

    private static func pruned(_ node: AccountLayout.Node, keeping groups: Set<String>) -> AccountLayout.Node? {
        switch node {
        case .group(let id):
            return groups.contains(id) ? node : nil
        case .split(let id, let axis, let weights, let children):
            let kept = zip(children, weights).compactMap { child, weight in
                pruned(child, keeping: groups).map { ($0, weight) }
            }
            guard kept.count > 1 else { return kept.first?.0 }
            return .split(id: id, axis: axis,
                          weights: WorkspaceLayout.normalizedWeights(kept.map(\.1), count: kept.count),
                          children: kept.map(\.0))
        }
    }

    private func publishServer(in layout: inout AccountLayout) {
        if let index = layout.servers.firstIndex(where: { $0.id == server.id }) {
            // The name is left alone: once listed, it is whatever a person last called it.
            layout.servers[index].signingKey = server.signingKey
        } else {
            layout.servers.append(.init(id: server.id, name: server.name, platform: "macos",
                                        signingKey: server.signingKey))
        }
    }

    // MARK: Folders

    private func pushFolders(_ layout: inout AccountLayout) {
        let before = Dictionary(baseline.folders.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Set(current.folders.map(\.id.rawValue))
        let deleted = Set(before.keys).subtracting(now)
        layout.folders.removeAll { folder in UUID(uuidString: folder.id).map(deleted.contains) ?? false }

        for folder in current.folders {
            let id = folder.id.rawValue
            let old = before[id]
            if let index = layout.folders.firstIndex(where: { UUID(uuidString: $0.id) == id }) {
                if old?.title != folder.title { layout.folders[index].title = folder.title }
                if old?.color != folder.color { layout.folders[index].color = folder.color.rawValue }
            } else if uploads.contains(id) || (old == nil && !known.contains(id)) || (old != folder && !known.contains(id)) {
                layout.folders.append(.init(id: folder.id.rawValue.uuidString, title: folder.title,
                                            color: folder.color.rawValue,
                                            order: (layout.folders.map(\.order).max() ?? -1) + 1))
            }
        }
        if Self.reordered(baseline.folders.map(\.id.rawValue), current.folders.map(\.id.rawValue)) {
            for (position, folder) in current.folders.enumerated() {
                if let index = layout.folders.firstIndex(where: { UUID(uuidString: $0.id) == folder.id.rawValue }) {
                    layout.folders[index].order = Double(position)
                }
            }
        }
    }

    /// Whether the items both sides hold changed places.
    private static func reordered(_ before: [UUID], _ after: [UUID]) -> Bool {
        let common = Set(before).intersection(after)
        return before.filter(common.contains) != after.filter(common.contains)
    }

    // MARK: Workspaces

    private func pushWorkspaces(_ layout: inout AccountLayout) {
        let before = Dictionary(baseline.workspaces.map { ($0.id.rawValue, $0) },
                                uniquingKeysWith: { first, _ in first })
        let now = Set(current.workspaces.map(\.id.rawValue))
        let deleted = Set(before.keys).subtracting(now)
        // Read before anything is removed, so a tab moved between workspaces keeps its own fields.
        let existingTabs = Self.tabs(in: layout)
        let holders = Self.holders(in: layout)
        layout.workspaces.removeAll { workspace in UUID(uuidString: workspace.id).map(deleted.contains) ?? false }

        let oldTabs = Self.tabs(in: baseline)
        let newTabs = Self.tabs(in: current)
        let closed = Set(oldTabs.keys).subtracting(newTabs.keys).subtracting(missing)

        for workspace in current.workspaces {
            let id = workspace.id.rawValue
            let old = before[id]
            if let index = layout.workspaces.firstIndex(where: { UUID(uuidString: $0.id) == id }) {
                var account = layout.workspaces[index]
                overlay(&account, old: old, new: workspace)
                let movedOut = old.map { Set($0.allTabs.map(\.id.rawValue)).subtracting(workspace.allTabs.map(\.id.rawValue))
                    .subtracting(missing) } ?? []
                let unsent = workspace.allTabs.contains {
                    uploads.contains($0.id.rawValue) && existingTabs[$0.id.rawValue] == nil
                }
                if unsent || (old.map({ Self.structure($0.layout) != Self.structure(workspace.layout) }) ?? true) {
                    rebuild(&account, from: workspace, existing: existingTabs,
                            removed: movedOut.union(closed), elsewhere: takenElsewhere(workspace, holders))
                }
                for groupIndex in account.groups.indices {
                    for tabIndex in account.groups[groupIndex].tabs.indices {
                        guard let tabID = UUID(uuidString: account.groups[groupIndex].tabs[tabIndex].id),
                              let tab = newTabs[tabID] else { continue }
                        overlay(&account.groups[groupIndex].tabs[tabIndex], old: oldTabs[tabID], new: tab)
                    }
                }
                layout.workspaces[index] = account
            } else if uploads.contains(id) || (old != workspace && !known.contains(id)) {
                var account = AccountLayout.Workspace(
                    id: id.uuidString, title: workspace.title,
                    order: (layout.workspaces.map(\.order).max() ?? -1) + 1,
                    layout: .group(""), groups: [])
                overlay(&account, old: nil, new: workspace)
                rebuild(&account, from: workspace, existing: existingTabs, removed: [],
                        elsewhere: takenElsewhere(workspace, holders))
                layout.workspaces.append(account)
            }
        }
        if Self.reordered(baseline.workspaces.map(\.id.rawValue), current.workspaces.map(\.id.rawValue)) {
            for (position, workspace) in current.workspaces.enumerated() {
                if let index = layout.workspaces.firstIndex(where: { UUID(uuidString: $0.id) == workspace.id.rawValue }) {
                    layout.workspaces[index].order = Double(position)
                }
            }
        }
    }

    /// Tabs of `workspace` that another device has put in a different one. A tab cannot change
    /// workspaces here, so writing it from this one would leave it in both.
    private func takenElsewhere(_ workspace: Workspace, _ holders: [UUID: UUID]) -> Set<UUID> {
        let id = workspace.id.rawValue
        return Set(workspace.allTabs.map(\.id.rawValue).filter { holders[$0].map { $0 != id } ?? false })
    }

    private static func holders(in layout: AccountLayout) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for workspace in layout.workspaces {
            guard let id = UUID(uuidString: workspace.id) else { continue }
            for tab in workspace.groups.flatMap(\.tabs) {
                if let tabID = UUID(uuidString: tab.id) { result[tabID] = id }
            }
        }
        return result
    }

    private func overlay(_ account: inout AccountLayout.Workspace, old: Workspace?, new: Workspace) {
        if old?.title != new.title { account.title = new.title }
        if old == nil || old?.emoji != new.emoji { account.emoji = new.emoji }
        if old == nil || old?.color != new.color { account.color = new.color?.rawValue }
        if old == nil || old?.folderID != new.folderID { account.folderID = new.folderID?.rawValue.uuidString }
        if old?.isPinned != new.isPinned { account.isPinned = new.isPinned }
    }

    /// Lays the account's workspace out as it is here. Tabs the account holds that are not here,
    /// being of a newer kind or added elsewhere a moment ago, stay in their group.
    private func rebuild(_ account: inout AccountLayout.Workspace, from workspace: Workspace,
                         existing: [UUID: AccountLayout.Tab], removed: Set<UUID>, elsewhere: Set<UUID>) {
        let placed = Set(workspace.allTabs.map(\.id.rawValue))
        var kept: [String: [AccountLayout.Tab]] = [:]
        var keptOrder: [String] = []
        for group in account.groups {
            let extra = group.tabs.filter { tab in
                guard let id = UUID(uuidString: tab.id) else { return true }
                return !placed.contains(id) && !removed.contains(id)
            }
            if !extra.isEmpty {
                kept[group.id.uppercased()] = extra
                keptOrder.append(group.id)
            }
        }
        let oldGroups = Dictionary(account.groups.map { ($0.id.uppercased(), $0) }, uniquingKeysWith: { first, _ in first })

        var groups: [AccountLayout.Group] = []
        for group in workspace.orderedGroups {
            let id = group.id.rawValue.uuidString
            var tabs: [AccountLayout.Tab] = group.tabs.compactMap { tab in
                if elsewhere.contains(tab.id.rawValue) { return nil }
                if let held = existing[tab.id.rawValue] { return held }
                // Deleted elsewhere and not yet taken off the screen here.
                return known.contains(tab.id.rawValue) && !uploads.contains(tab.id.rawValue) ? nil : export(tab)
            }
            tabs += kept.removeValue(forKey: id) ?? []
            guard !tabs.isEmpty else { continue }
            var value = oldGroups[id] ?? AccountLayout.Group(id: id, tabs: [])
            value.tabs = tabs
            groups.append(value)
        }
        var node = Self.node(workspace.layout, holding: Set(groups.map(\.id)))
        for id in keptOrder {
            guard let tabs = kept[id.uppercased()], var group = oldGroups[id.uppercased()] else { continue }
            group.tabs = tabs
            groups.append(group)
            let leaf = AccountLayout.Node.group(group.id)
            node = node.map {
                .split(id: UUID().uuidString, axis: .horizontal, weights: [0.5, 0.5], children: [$0, leaf])
            } ?? leaf
        }
        guard let node else { return }
        account.layout = node
        account.groups = groups
    }

    private static func node(_ layout: WorkspaceLayout, holding groups: Set<String>) -> AccountLayout.Node? {
        switch layout {
        case .group(let group):
            let id = group.id.rawValue.uuidString
            return groups.contains(id) ? .group(id) : nil
        case .split(let id, let orientation, let children, let weights):
            let kept = zip(children, weights).compactMap { child, weight in
                node(child, holding: groups).map { ($0, weight) }
            }
            guard kept.count > 1 else { return kept.first?.0 }
            return .split(id: id.rawValue.uuidString, axis: orientation == .horizontal ? .horizontal : .vertical,
                          weights: WorkspaceLayout.normalizedWeights(kept.map(\.1), count: kept.count),
                          children: kept.map(\.0))
        }
    }

    /// The arrangement alone: which groups and tabs sit where, and how the space is shared.
    private static func structure(_ layout: WorkspaceLayout) -> [String] {
        switch layout {
        case .group(let group):
            return ["group", group.id.rawValue.uuidString] + group.tabs.map(\.id.rawValue.uuidString)
        case .split(let id, let orientation, let children, let weights):
            return ["split", id.rawValue.uuidString, orientation.rawValue]
                + weights.map { String(format: "%.4f", $0) } + children.flatMap(structure) + ["end"]
        }
    }

    // MARK: Tabs

    private static func tabs(in snapshot: WorkspaceStoreSnapshot) -> [UUID: Tab] {
        Dictionary(snapshot.workspaces.flatMap(\.allTabs).map { ($0.id.rawValue, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    private static func tabs(in layout: AccountLayout) -> [UUID: AccountLayout.Tab] {
        var result: [UUID: AccountLayout.Tab] = [:]
        for tab in layout.workspaces.flatMap(\.groups).flatMap(\.tabs) {
            if let id = UUID(uuidString: tab.id) { result[id] = tab }
        }
        return result
    }

    private func export(_ tab: Tab) -> AccountLayout.Tab {
        var account = AccountLayout.Tab(id: tab.id.rawValue.uuidString, title: tab.displayTitle, kind: .terminal,
                                        serverID: tab.serverID ?? server.id)
        overlay(&account, old: nil, new: tab)
        return account
    }

    private func overlay(_ account: inout AccountLayout.Tab, old: Tab?, new: Tab) {
        // A terminal's own title can change many times a second, and each server reports it live.
        // It is written when the tab is first sent or renamed, never for itself.
        if old == nil || old?.customTitle != new.customTitle
            || (new.terminalSession == nil && old?.displayTitle != new.displayTitle) {
            account.title = new.displayTitle
        }
        if old == nil || old?.customTitle != new.customTitle { account.customTitle = new.customTitle }
        if old != nil, old?.serverID != new.serverID { account.serverID = new.serverID ?? server.id }
        switch new.content {
        case .terminal(let session):
            account.kind = .terminal
            if old == nil || old?.terminalSession?.workingDirectory != session.workingDirectory {
                account.directory = session.workingDirectory?.path ?? account.directory
            }
            if new.serverID == nil, let held = sessions[new.id.rawValue] {
                account.sessionID = held.uuidString
            } else if let remote = new.serverSessionID, old?.serverSessionID != remote || old == nil {
                account.sessionID = remote
            }
        case .browser(let session):
            account.kind = .browser
            if old == nil || old?.browserSession?.url != session.url { account.url = session.url.absoluteString }
            if old == nil || old?.browserSession?.profile != session.profile {
                account.profileID = session.profile?.persistentStoreID.uuidString
            }
        case .conversation(let session):
            account.kind = .conversation
            if old == nil || old?.conversationSession != session {
                var value = account.conversation
                    ?? .init(id: "", agent: session.agent.value, baseFolder: session.baseFolder, folder: session.folder)
                if let id = session.conversationID { value.id = id }
                value.agent = session.agent.value
                value.baseFolder = session.baseFolder
                value.folder = session.folder
                account.conversation = value
            }
        }
    }
}

/// Brings the account copy onto this Mac. Panes already here keep their identity, so nothing
/// running is restarted by a change made elsewhere.
struct AccountWorkspaceImport: Sendable {
    struct Result: Sendable {
        var folders: [WorkspaceFolder]
        var workspaces: [Workspace]
        /// Tabs closed elsewhere. Their panes go away; their sessions are left running.
        var removed: [Tab]
        var snippets: [TerminalSnippet]
        /// New terminal panes that show a session this Mac's server already holds.
        var adoptions: [TerminalSessionID: UUID]
        var known: Set<UUID>
    }

    var snapshot: WorkspaceStoreSnapshot
    var localServerID: String
    var known: Set<UUID>
    var snippets: [TerminalSnippet] = []
    /// The session this Mac's server holds for each local terminal tab.
    var sessions: [UUID: UUID] = [:]
    /// The session last sent for each tab.
    var sentSessions: [UUID: UUID] = [:]

    /// nil when the account holds no workspaces, which says nothing about what to close here.
    func apply(_ layout: AccountLayout) -> Result? {
        guard !layout.workspaces.isEmpty else { return nil }
        let localTabs = Dictionary(snapshot.workspaces.flatMap(\.allTabs).map { ($0.id.rawValue, $0) },
                                   uniquingKeysWith: { first, _ in first })
        var adoptions: [TerminalSessionID: UUID] = [:]
        var replaced: [Tab] = []
        var accountIDs = Set<UUID>()
        for folder in layout.folders { if let id = UUID(uuidString: folder.id) { accountIDs.insert(id) } }
        for workspace in layout.workspaces {
            if let id = UUID(uuidString: workspace.id) { accountIDs.insert(id) }
            for tab in workspace.groups.flatMap(\.tabs) {
                if let id = UUID(uuidString: tab.id) { accountIDs.insert(id) }
            }
        }

        let folders = importFolders(layout)
        let folderIDs = Set(folders.map(\.id))
        let localWorkspaces = Dictionary(snapshot.workspaces.map { ($0.id.rawValue, $0) },
                                         uniquingKeysWith: { first, _ in first })
        var workspaces: [Workspace] = []
        var taken = Set<UUID>()
        // Two devices moving one tab can leave it in two places; it gets one pane.
        var placed = Set<UUID>()
        for account in Self.ordered(layout.workspaces, by: \.order) {
            guard let id = UUID(uuidString: account.id), !taken.contains(id) else { continue }
            let local = localWorkspaces[id]
            var groups: [String: TabGroup] = [:]
            for group in account.groups {
                guard let groupID = UUID(uuidString: group.id) else { continue }
                let held = local?.group(id: TabGroupID(rawValue: groupID))
                var tabs = group.tabs.compactMap { value -> Tab? in
                    guard let id = UUID(uuidString: value.id), !placed.contains(id),
                          let made = tab(value, local: localTabs,
                                         sharingAllowed: layout.browserSharingAllowed(tabID: id),
                                         adoptions: &adoptions, replaced: &replaced)
                    else { return nil }
                    placed.insert(id)
                    return made
                }
                // A tab made here that the account has not been given yet stays beside its neighbours.
                tabs += (held?.tabs ?? []).filter { !accountIDs.contains($0.id.rawValue) && !known.contains($0.id.rawValue) }
                guard !tabs.isEmpty else { continue }
                groups[group.id] = TabGroup(id: TabGroupID(rawValue: groupID), tabs: tabs,
                                            selectedTabID: held?.selectedTabID)
            }
            guard let node = Self.layout(account.layout, groups: groups) else { continue }
            var workspace = Workspace(
                id: WorkspaceID(rawValue: id), title: account.title, emoji: account.emoji,
                color: account.color.flatMap(WorkspaceColor.init(rawValue:)), layout: node,
                focusedTabGroupID: local?.focusedTabGroupID,
                folderID: account.folderID.flatMap { UUID(uuidString: $0) }.map(WorkspaceFolderID.init(rawValue:))
                    .flatMap { folderIDs.contains($0) ? $0 : nil },
                isPinned: account.isPinned, settingsOverrides: local?.settingsOverrides)
            if workspace.focusedTabGroup == nil, let first = workspace.orderedGroups.first {
                workspace.focusedTabGroupID = first.id
            }
            taken.insert(id)
            workspaces.append(workspace)
        }
        // Made here and not yet in the account.
        workspaces += snapshot.workspaces.filter {
            !accountIDs.contains($0.id.rawValue) && !known.contains($0.id.rawValue)
        }

        let remaining = Set(workspaces.flatMap(\.allTabs).map(\.id.rawValue))
        let removed = snapshot.workspaces.flatMap(\.allTabs).filter { !remaining.contains($0.id.rawValue) }
        for snippet in layout.snippets { if let id = UUID(uuidString: snippet.id) { accountIDs.insert(id) } }
        return Result(folders: folders, workspaces: workspaces, removed: removed + replaced,
                      snippets: importSnippets(layout), adoptions: adoptions, known: accountIDs)
    }

    private func importSnippets(_ layout: AccountLayout) -> [TerminalSnippet] {
        var taken = Set<UUID>()
        var result: [TerminalSnippet] = layout.snippets.compactMap { account in
            guard let id = UUID(uuidString: account.id), taken.insert(id).inserted else { return nil }
            // Shown as a prompt when the kind is newer than this version; the account keeps it.
            return TerminalSnippet(id: id, title: account.title, text: account.text,
                                   kind: TerminalSnippet.Kind(rawValue: account.kind) ?? .prompt,
                                   workspaceID: account.workspaceID.flatMap { UUID(uuidString: $0) })
        }
        result += snippets.filter { !taken.contains($0.id) && !known.contains($0.id) }
        return result
    }

    /// The session another device put under a tab in place of the one shown here, or nil to keep
    /// this Mac's. When both changed, this Mac's has already been sent if its shell is running.
    private func replacement(for account: AccountLayout.Tab, id: UUID) -> UUID? {
        guard let theirs = account.sessionID.flatMap({ UUID(uuidString: $0) }),
              theirs != sessions[id], theirs != sentSessions[id] else { return nil }
        return theirs
    }

    /// Whether another device put a different session under a tab of another server.
    private static func followsAnotherSession(_ account: AccountLayout.Tab, on serverID: String, than held: Tab) -> Bool {
        guard let theirs = account.sessionID.flatMap({ UUID(uuidString: $0) }) else { return false }
        if held.serverID != serverID { return true }
        guard let shown = held.serverSessionID.flatMap({ UUID(uuidString: $0) }) else { return false }
        return shown != theirs
    }

    private static func ordered<Element>(_ values: [Element], by order: (Element) -> Double) -> [Element] {
        values.enumerated()
            .sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }
            .map(\.element)
    }

    private func importFolders(_ layout: AccountLayout) -> [WorkspaceFolder] {
        let local = Dictionary(snapshot.folders.map { ($0.id.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [WorkspaceFolder] = []
        var taken = Set<UUID>()
        for account in Self.ordered(layout.folders, by: \.order) {
            guard let id = UUID(uuidString: account.id), taken.insert(id).inserted else { continue }
            var folder = local[id] ?? WorkspaceFolder(id: WorkspaceFolderID(rawValue: id), title: account.title)
            folder.title = account.title
            if let color = account.color.flatMap(WorkspaceColor.init(rawValue:)) { folder.color = color }
            result.append(folder)
        }
        result += snapshot.folders.filter { !taken.contains($0.id.rawValue) && !known.contains($0.id.rawValue) }
        return result
    }

    private static func layout(_ node: AccountLayout.Node, groups: [String: TabGroup]) -> WorkspaceLayout? {
        switch node {
        case .group(let id):
            return groups[id].map(WorkspaceLayout.group)
        case .split(let id, let axis, let weights, let children):
            let kept = children.enumerated().compactMap { index, child in
                layout(child, groups: groups).map { ($0, index < weights.count ? weights[index] : 0) }
            }
            guard kept.count > 1, let splitID = UUID(uuidString: id) else { return kept.first?.0 }
            return .split(id: SplitNodeID(rawValue: splitID),
                          orientation: axis == .horizontal ? .horizontal : .vertical,
                          children: kept.map(\.0),
                          weights: WorkspaceLayout.normalizedWeights(kept.map(\.1), count: kept.count))
        }
    }

    /// nil for a kind of tab this version does not know, or one it cannot make a pane for.
    private func tab(_ account: AccountLayout.Tab, local: [UUID: Tab], sharingAllowed: Bool,
                     adoptions: inout [TerminalSessionID: UUID], replaced: inout [Tab]) -> Tab? {
        guard let id = UUID(uuidString: account.id) else { return nil }
        let serverID = account.serverID == localServerID ? nil : account.serverID
        if var held = local[id] {
            let before = held
            held.customTitle = account.customTitle
            held.serverID = serverID
            held.serverSessionID = serverID == nil ? nil : account.sessionID
            switch held.content {
            case .terminal(let session):
                if serverID == nil, let theirs = replacement(for: account, id: id) {
                    // A new pane for the other session. The one it replaces is detached, not stopped.
                    let next = TerminalSession(workingDirectory: session.workingDirectory)
                    adoptions[next.id] = theirs
                    replaced.append(held)
                    held.content = .terminal(next)
                } else if let serverID, Self.followsAnotherSession(account, on: serverID, than: before) {
                    // The pane is bound to the session it was opened for, so a new one takes its place.
                    replaced.append(before)
                    held.content = .terminal(TerminalSession(workingDirectory: session.workingDirectory))
                }
            case .browser(var session):
                let original = session
                if sharingAllowed, let profileID = account.profileID.flatMap(UUID.init(uuidString:)),
                   session.profile?.persistentStoreID != profileID {
                    session.profile = BrowserDataProfile(scope: .workspace, persistentStoreID: profileID)
                }
                if let url = account.url.flatMap(URL.init(string:)), url != session.url {
                    session.url = url
                }
                if session != original { held.content = .browser(session) }
            case .conversation(var session):
                if let conversation = account.conversation {
                    if !conversation.id.isEmpty { session.conversationID = conversation.id }
                    session.baseFolder = conversation.baseFolder
                    session.folder = conversation.folder
                    held.content = .conversation(session)
                }
            }
            return held
        }
        let content: TabContent
        switch account.kind {
        case .terminal:
            let session = TerminalSession(workingDirectory: account.directory.map { URL(fileURLWithPath: $0) })
            if serverID == nil, let held = account.sessionID.flatMap({ UUID(uuidString: $0) }) {
                adoptions[session.id] = held
            }
            content = .terminal(session)
        case .browser:
            guard let url = account.url.flatMap(URL.init(string:)) else { return nil }
            let profile = sharingAllowed ? account.profileID.flatMap(UUID.init(uuidString:)).map {
                BrowserDataProfile(scope: .workspace, persistentStoreID: $0)
            } : nil
            content = .browser(BrowserSession(url: url, profile: profile))
        case .conversation:
            guard let conversation = account.conversation else { return nil }
            content = .conversation(ConversationPaneSession(
                conversationID: conversation.id.isEmpty ? nil : conversation.id,
                agent: ConversationAgent(conversation.agent), baseFolder: conversation.baseFolder,
                folder: conversation.folder, title: account.title))
        default:
            return nil
        }
        return Tab(id: TabID(rawValue: id), content: content, customTitle: account.customTitle,
                   serverID: serverID, serverSessionID: serverID == nil ? nil : account.sessionID)
    }
}
