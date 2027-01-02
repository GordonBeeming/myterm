import Foundation

extension AccountLayout {
    /// Three-way merge by id. A delete wins only when the other side left that item alone; where
    /// both sides changed the same field, `local` wins.
    public static func merge(base: AccountLayout, local: AccountLayout, remote: AccountLayout) -> AccountLayout {
        AccountLayoutMerger(base: base, local: local, remote: remote).merged()
    }
}

/// Tabs are resolved first, across every workspace, so a tab moved between workspaces is one item.
/// A surviving tab keeps its group alive, and a surviving group its workspace.
private struct AccountLayoutMerger {
    typealias Layout = AccountLayout

    /// What counts as a change to a tab. Its position among its neighbours does not.
    struct PlacedTab: Equatable {
        var tab: Layout.Tab
        var group: String
    }

    struct Index {
        var tabs: [String: PlacedTab] = [:]
        var groups: [String: Layout.Group] = [:]
        var groupWorkspace: [String: String] = [:]
        var workspaces: [String: Layout.Workspace] = [:]

        init(_ layout: Layout) {
            for workspace in layout.workspaces {
                workspaces[workspace.id] = workspace
                for group in workspace.groups {
                    groups[group.id] = group
                    groupWorkspace[group.id] = workspace.id
                    for tab in group.tabs { tabs[tab.id] = PlacedTab(tab: tab, group: group.id) }
                }
            }
        }
    }

    let base: Layout
    let local: Layout
    let remote: Layout

    func merged() -> Layout {
        Layout(
            version: max(local.version, remote.version),
            servers: Self.items(base.servers, local.servers, remote.servers) { b, l, r in
                Layout.Server(id: l.id, name: Self.field(b?.name, l.name, r.name),
                              platform: Self.field(b?.platform, l.platform, r.platform),
                              signingKey: Self.field(b?.signingKey, l.signingKey, r.signingKey),
                              unknownFields: Self.unknown(b?.unknownFields, l.unknownFields, r.unknownFields))
            },
            folders: Self.items(base.folders, local.folders, remote.folders) { b, l, r in
                Layout.Folder(id: l.id, title: Self.field(b?.title, l.title, r.title),
                              color: Self.field(b.map(\.color), l.color, r.color),
                              order: Self.field(b?.order, l.order, r.order),
                              unknownFields: Self.unknown(b?.unknownFields, l.unknownFields, r.unknownFields))
            },
            workspaces: workspaces(),
            snippets: Self.items(base.snippets, local.snippets, remote.snippets) { b, l, r in
                Layout.Snippet(id: l.id, title: Self.field(b?.title, l.title, r.title),
                               text: Self.field(b?.text, l.text, r.text),
                               kind: Self.field(b?.kind, l.kind, r.kind),
                               workspaceID: Self.field(b.map(\.workspaceID), l.workspaceID, r.workspaceID),
                               unknownFields: Self.unknown(b?.unknownFields, l.unknownFields, r.unknownFields))
            },
            // The stored copy's history carries on; a device recovering it names a new one itself.
            lineage: remote.lineage,
            unknownFields: Self.unknown(base.unknownFields, local.unknownFields, remote.unknownFields))
    }

    // MARK: Workspaces

    private func workspaces() -> [Layout.Workspace] {
        let b = Index(base), l = Index(local), r = Index(remote)

        var tabs: [String: PlacedTab] = [:]
        for id in Set(l.tabs.keys).union(r.tabs.keys) {
            tabs[id] = Self.resolve(b.tabs[id], l.tabs[id], r.tabs[id]) { base, local, remote in
                PlacedTab(tab: Self.tab(base?.tab, local.tab, remote.tab),
                          group: Self.field(base?.group, local.group, remote.group))
            }
        }

        var groupWorkspace: [String: String] = [:]
        for id in Set(l.groupWorkspace.keys).union(r.groupWorkspace.keys) {
            guard let local = l.groupWorkspace[id] else { groupWorkspace[id] = r.groupWorkspace[id]; continue }
            guard let remote = r.groupWorkspace[id] else { groupWorkspace[id] = local; continue }
            groupWorkspace[id] = Self.field(b.groupWorkspace[id], local, remote)
        }

        let ids = Self.order(base.workspaces.map(\.id), local.workspaces.map(\.id), remote.workspaces.map(\.id))
        var result: [Layout.Workspace] = []
        for id in ids {
            let original = b.workspaces[id], mine = l.workspaces[id], theirs = r.workspaces[id]
            let kept = Self.resolveWorkspace(original, mine, theirs) { base, local, remote in
                Layout.Workspace(
                    id: id, title: Self.field(base?.title, local.title, remote.title),
                    emoji: Self.field(base.map(\.emoji), local.emoji, remote.emoji),
                    color: Self.field(base.map(\.color), local.color, remote.color),
                    folderID: Self.field(base.map(\.folderID), local.folderID, remote.folderID),
                    isPinned: Self.field(base?.isPinned, local.isPinned, remote.isPinned),
                    order: Self.field(base?.order, local.order, remote.order),
                    layout: Self.field(base?.layout, local.layout, remote.layout),
                    groups: local.groups,
                    browserPolicies: Self.browserPolicies(base?.browserPolicies ?? [:], local.browserPolicies, remote.browserPolicies),
                    mobileBrowserFallback: (local.mobileBrowserFallback || remote.mobileBrowserFallback),
                    unknownFields: Self.unknown(base?.unknownFields, local.unknownFields, remote.unknownFields))
            }

            var members = Set(tabs.values.compactMap { groupWorkspace[$0.group] == id ? $0.group : nil })
            if members.isEmpty, let kept {
                // One side deleted it and the other changed only the workspace itself, so its
                // tabs come back with it.
                if mine == nil || theirs == nil {
                    for group in kept.groups {
                        for tab in group.tabs where tabs[tab.id] == nil {
                            tabs[tab.id] = PlacedTab(tab: tab, group: group.id)
                            members.insert(group.id)
                            groupWorkspace[group.id] = id
                        }
                    }
                }
            }
            guard var workspace = kept ?? (members.isEmpty ? nil : mine ?? theirs) else { continue }

            let preferred = Self.field(original?.layout, mine?.layout ?? workspace.layout,
                                       theirs?.layout ?? workspace.layout)
            var groupOrder = preferred.groupIDs
            for other in [mine?.layout, theirs?.layout].compactMap({ $0 }) {
                groupOrder += other.groupIDs.filter { !groupOrder.contains($0) }
            }
            groupOrder += members.sorted().filter { !groupOrder.contains($0) }
            var present = groupOrder.filter(members.contains)
            // Every tab closed, one by one, leaves the workspace with one empty group.
            if present.isEmpty, let first = preferred.groupIDs.first { present = [first] }

            workspace.groups = present.map { groupID in
                let order = Self.order(b.groups[groupID]?.tabs.map(\.id) ?? [],
                                       l.groups[groupID]?.tabs.map(\.id) ?? [],
                                       r.groups[groupID]?.tabs.map(\.id) ?? [])
                var placed = order.compactMap { tabs[$0]?.group == groupID ? tabs[$0]?.tab : nil }
                placed += tabs.values.filter { $0.group == groupID && !order.contains($0.tab.id) }
                    .map(\.tab).sorted { $0.id < $1.id }
                let unknown = Self.unknown(b.groups[groupID]?.unknownFields,
                                           l.groups[groupID]?.unknownFields ?? r.groups[groupID]?.unknownFields ?? .init(),
                                           r.groups[groupID]?.unknownFields ?? l.groups[groupID]?.unknownFields ?? .init())
                return Layout.Group(id: groupID, tabs: placed, unknownFields: unknown)
            }
            workspace.layout = Self.arrange(preferred, groups: present) ?? workspace.layout
            result.append(workspace)
        }
        return result
    }

    /// Merge endpoint entries independently. A denial is monotonic across concurrent writers;
    /// only the endpoint that owns an entry can publish a later allow after observing that denial.
    private static func browserPolicies(_ base: [String: Layout.BrowserPolicy],
                                        _ local: [String: Layout.BrowserPolicy],
                                        _ remote: [String: Layout.BrowserPolicy]) -> [String: Layout.BrowserPolicy] {
        var result: [String: Layout.BrowserPolicy] = [:]
        for endpoint in Set(base.keys).union(local.keys).union(remote.keys) {
            let b = base[endpoint], l = local[endpoint], r = remote[endpoint]
            guard let selected = resolve(b, l, r, both: { base, local, remote in
                Layout.BrowserPolicy(
                    allowed: Self.policyAllowed(base: base?.allowed, local: local.allowed, remote: remote.allowed),
                    profileID: field(base?.profileID, local.profileID, remote.profileID))
            }) else { continue }
            result[endpoint] = selected
        }
        return result
    }

    private static func policyAllowed(base: Bool?, local: Bool, remote: Bool) -> Bool {
        guard let base else { return local && remote }
        if local == base { return remote }
        if remote == base { return local }
        return local && remote
    }

    /// Makes the tree's leaves exactly `groups`.
    private static func arrange(_ tree: Layout.Node, groups: [String]) -> Layout.Node? {
        var placed = Set<String>()
        var node = prune(tree, keeping: Set(groups), placed: &placed)
        for group in groups where !placed.contains(group) {
            switch node {
            case nil:
                node = .group(group)
            case .split(let id, let axis, let weights, let children):
                let share = weights.isEmpty ? 1 : weights.reduce(0, +) / Double(weights.count)
                node = .split(id: id, axis: axis, weights: weights + [share], children: children + [.group(group)])
            case .group(let first):
                // Named after the group so that two devices merging the same edits agree.
                node = .split(id: group, axis: .horizontal, weights: [0.5, 0.5],
                              children: [.group(first), .group(group)])
            }
        }
        return node
    }

    private static func prune(_ node: Layout.Node, keeping: Set<String>, placed: inout Set<String>) -> Layout.Node? {
        switch node {
        case .group(let id):
            guard keeping.contains(id), placed.insert(id).inserted else { return nil }
            return node
        case .split(let id, let axis, let weights, let children):
            var kept: [(node: Layout.Node, weight: Double)] = []
            for (index, child) in children.enumerated() {
                guard let next = prune(child, keeping: keeping, placed: &placed) else { continue }
                kept.append((next, index < weights.count ? weights[index] : 1))
            }
            if kept.count < 2 { return kept.first?.node }
            if kept.count == children.count {
                return .split(id: id, axis: axis, weights: weights, children: kept.map(\.node))
            }
            let total = kept.reduce(0) { $0 + $1.weight }
            return .split(id: id, axis: axis, weights: kept.map { total > 0 ? $0.weight / total : 1 },
                          children: kept.map(\.node))
        }
    }

    // MARK: Three-way rules

    private static func field<Value: Equatable>(_ base: Value?, _ local: Value, _ remote: Value) -> Value {
        guard let base else { return local }
        return local == base ? remote : local
    }

    /// nil means the item is deleted.
    private static func resolve<Item: Equatable>(_ base: Item?, _ local: Item?, _ remote: Item?,
                                                 both: (Item?, Item, Item) -> Item) -> Item? {
        switch (local, remote) {
        case (let local?, let remote?): both(base, local, remote)
        case (let local?, nil): base == local ? nil : local
        case (nil, let remote?): base == remote ? nil : remote
        case (nil, nil): nil
        }
    }

    /// Workspace policy publications do not turn a concurrent workspace deletion into an edit.
    private static func resolveWorkspace(_ base: Layout.Workspace?, _ local: Layout.Workspace?,
                                         _ remote: Layout.Workspace?,
                                         both: (Layout.Workspace?, Layout.Workspace, Layout.Workspace) -> Layout.Workspace)
        -> Layout.Workspace? {
        switch (local, remote) {
        case (let local?, let remote?): both(base, local, remote)
        case (let local?, nil): base.map { structureEqual($0, local) ? nil : local } ?? local
        case (nil, let remote?): base.map { structureEqual($0, remote) ? nil : remote } ?? remote
        case (nil, nil): nil
        }
    }

    private static func structureEqual(_ lhs: Layout.Workspace, _ rhs: Layout.Workspace) -> Bool {
        var lhs = lhs, rhs = rhs
        lhs.browserPolicies = [:]; rhs.browserPolicies = [:]
        lhs.mobileBrowserFallback = false; rhs.mobileBrowserFallback = false
        return lhs == rhs
    }

    private static func items<Item: Identifiable & Equatable>(
        _ base: [Item], _ local: [Item], _ remote: [Item], both: (Item?, Item, Item) -> Item
    ) -> [Item] where Item.ID == String {
        func index(_ items: [Item]) -> [String: Item] {
            Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }
        let b = index(base), l = index(local), r = index(remote)
        return order(base.map(\.id), local.map(\.id), remote.map(\.id)).compactMap {
            resolve(b[$0], l[$0], r[$0], both: both)
        }
    }

    /// Every id of both sides once. The side that reordered decides the order (local when both
    /// did); ids only the other side has follow the neighbour they follow there.
    private static func order(_ base: [String], _ local: [String], _ remote: [String]) -> [String] {
        let known = Set(base)
        func reordered(_ side: [String]) -> Bool {
            let present = Set(side)
            return side.filter(known.contains) != base.filter(present.contains)
        }
        let localLeads = reordered(local) || !reordered(remote)
        var result: [String] = []
        var seen = Set<String>()
        for id in localLeads ? local : remote where seen.insert(id).inserted { result.append(id) }
        var previous: String?
        for id in localLeads ? remote : local {
            if seen.insert(id).inserted {
                if let previous, let at = result.firstIndex(of: previous) { result.insert(id, at: at + 1) }
                else { result.insert(id, at: 0) }
            }
            previous = id
        }
        return result
    }

    private static func tab(_ base: Layout.Tab?, _ local: Layout.Tab, _ remote: Layout.Tab) -> Layout.Tab {
        Layout.Tab(
            id: local.id, title: field(base?.title, local.title, remote.title),
            customTitle: field(base.map(\.customTitle), local.customTitle, remote.customTitle),
            kind: field(base?.kind, local.kind, remote.kind),
            serverID: field(base?.serverID, local.serverID, remote.serverID),
            sessionID: field(base.map(\.sessionID), local.sessionID, remote.sessionID),
            directory: field(base.map(\.directory), local.directory, remote.directory),
            url: field(base.map(\.url), local.url, remote.url),
            profileID: field(base.map(\.profileID), local.profileID, remote.profileID),
            conversation: field(base.map(\.conversation), local.conversation, remote.conversation),
            unknownFields: unknown(base?.unknownFields, local.unknownFields, remote.unknownFields))
    }

    private static func unknown(_ base: AccountLayoutUnknownFields?, _ local: AccountLayoutUnknownFields,
                                _ remote: AccountLayoutUnknownFields) -> AccountLayoutUnknownFields {
        var values: [String: AccountLayoutValue] = [:]
        for key in Set(local.values.keys).union(remote.values.keys) {
            let mine = local.values[key], theirs = remote.values[key]
            guard let base else { values[key] = mine ?? theirs; continue }
            values[key] = mine == base.values[key] ? theirs : mine
        }
        return AccountLayoutUnknownFields(values)
    }
}
