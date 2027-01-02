import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

actor FakeLayouts: AccountWorkspaceLayouts {
    var layout: AccountLayout
    var refreshFails = false
    private(set) var edits = 0

    init(_ layout: AccountLayout = AccountLayout()) { self.layout = layout }

    func currentLayout() -> AccountLayout? { layout }
    func currentRevision() -> Int64 { Int64(edits) }
    func edit(_ change: @Sendable (inout AccountLayout) throws -> Void) async throws {
        if holds {
            holds = false
            isHolding = true
            await withCheckedContinuation { held = $0 }
            editWasCancelled = Task.isCancelled
        }
        try change(&layout)
        edits += 1
    }
    func refresh() throws {
        if refreshFails { throw CocoaError(.fileReadUnknown) }
    }
    private(set) var isHolding = false
    private(set) var editWasCancelled = false
    private var holds = false
    private var held: CheckedContinuation<Void, Never>?
    func holdNextEdit() { holds = true }
    func release() {
        held?.resume()
        held = nil
    }
    func change(_ change: @Sendable (inout AccountLayout) -> Void) { change(&layout) }
    func failRefresh() { refreshFails = true }
}

/// What `AccountWorkspaceSyncTests` and `AccountWorkspaceSyncOfflineTests` share.
@MainActor
class AccountWorkspaceSyncTestCase: XCTestCase {
    let server = AccountServerIdentity(id: "mac", name: "Mac", signingKey: "key")
    var folder: URL!
    var released: [Tab] = []
    var adopted: [TerminalSessionID: UUID] = [:]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        released = []
        adopted = [:]
        sessions = [:]
        stopped = []
        applyFails = false
        afterApply = nil
        suite = UUID().uuidString
    }

    override func tearDownWithError() throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try FileManager.default.removeItem(at: folder)
    }

    var storeURL: URL { folder.appendingPathComponent("workspace-state.json") }

    func makeStore() throws -> WorkspaceStore { try WorkspaceStore(persistenceURL: storeURL) }

    var sessions: [TerminalSessionID: UUID] = [:]
    var stopped: Set<TerminalSessionID> = []
    var applyFails = false
    var afterApply: (() throws -> Void)?
    var removals: AccountDeletionLog!
    var snippets: DesktopTerminalSnippetStore!
    var suite = ""

    /// A sync as the app makes one at launch, with the removals and snippets saved beside the store.
    func makeSync(_ store: WorkspaceStore, _ layouts: FakeLayouts, policyEndpoint: String? = nil) -> AccountWorkspaceSync {
        let snippets = DesktopTerminalSnippetStore(defaults: UserDefaults(suiteName: suite)!)
        let removals = AccountDeletionLog(file: folder.appendingPathComponent("account-deletions.json")) {
            AccountDeletionLog.items(of: store.snapshot, snippets: snippets.snippets)
        }
        self.snippets = snippets
        self.removals = removals
        store.onChange = { MainActor.assumeIsolated { removals.contentChanged() } }
        snippets.onChange = { MainActor.assumeIsolated { removals.contentChanged() } }
        return AccountWorkspaceSync(
            store: store, layouts: layouts, account: "account", server: server,
            clientEndpointID: policyEndpoint,
            browserPolicy: { workspace in
                let preferences = try? store.resolvedSettings(for: workspace.id)
                return AccountLayout.BrowserPolicy(allowed: preferences?.sharesBrowserSignInsWithCompanion == true,
                                                   profileID: workspace.id.rawValue.uuidString)
            },
            stateFile: folder.appendingPathComponent("account-workspaces.json"),
            sessionID: { [unowned self] in sessions[$0] },
            apply: { [unowned self] result in
                if applyFails { throw CocoaError(.fileWriteOutOfSpace) }
                released += result.removed
                adopted.merge(result.adoptions) { _, new in new }
                try store.replaceFromAccount(folders: result.folders, workspaces: result.workspaces)
                try afterApply?()
            },
            snippets: snippets, removals: removals,
            isRunningShell: { [unowned self] in !stopped.contains($0) })
    }

    func tab(_ id: UUID = UUID(), kind: AccountLayout.TabKind = .terminal, server: String = "mac",
                     session: UUID? = nil) -> AccountLayout.Tab {
        .init(id: id.uuidString, title: "Terminal", kind: kind, serverID: server, sessionID: session?.uuidString)
    }

    func workspace(_ title: String, tabs: [AccountLayout.Tab], id: UUID = UUID()) -> AccountLayout.Workspace {
        let group = UUID().uuidString
        return .init(id: id.uuidString, title: title, layout: .group(group), groups: [.init(id: group, tabs: tabs)])
    }

    func sharedAccount() -> (AccountLayout, AccountLayout.Tab, AccountLayout.Tab) {
        let first = tab(), second = tab()
        return (AccountLayout(workspaces: [workspace("Shared", tabs: [first, second])]), first, second)
    }

    func shared(_ store: WorkspaceStore) throws -> Workspace {
        try XCTUnwrap(store.workspaces.first { $0.title == "Shared" })
    }
}

@MainActor
final class AccountWorkspaceSyncTests: AccountWorkspaceSyncTestCase {
    func testSyncPublishesExplicitEndpointPolicyAndRecomputesDenial() async throws {
        let store = try makeStore()
        try store.createWorkspace(title: "Shared")
        let layouts = FakeLayouts()
        let sync = makeSync(store, layouts, policyEndpoint: "mac-a")

        await sync.sync()
        var published = await layouts.layout
        let workspaceID = try XCTUnwrap(store.workspaces.first).id.rawValue.uuidString
        XCTAssertEqual(published.workspaces.first?.browserPolicies["mac-a"]?.allowed, true)
        XCTAssertEqual(published.workspaces.first?.browserPolicies["mac-a"]?.profileID, workspaceID)

        try store.updateGlobalSettings { $0.sharesBrowserSignInsWithCompanion = false }
        await sync.sync()
        published = await layouts.layout
        XCTAssertEqual(published.workspaces.first?.browserPolicies["mac-a"]?.allowed, false)
    }

    func testClearingObsoleteDenialPreservesKnownDevicePolicy() async throws {
        var shared = workspace("Shared", tabs: [])
        shared.browserPolicies["founder"] = .init(allowed: false, profileID: "shared-profile")
        shared.browserPolicies["removed-device"] = .init(allowed: false, profileID: "shared-profile")
        shared.browserPolicies["active-device"] = .init(allowed: true, profileID: "shared-profile")
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared]))
        let store = try makeStore()
        try store.updateGlobalSettings { $0.sharesBrowserSignInsWithCompanion = false }
        let sync = makeSync(store, layouts, policyEndpoint: "founder")

        let cleared = try await sync.clearObsoleteBrowserDenials(knownEndpointIDs: ["active-device"])
        XCTAssertEqual(cleared, 1)

        let result = await layouts.layout.workspaces[0].browserPolicies
        XCTAssertEqual(result["founder"]?.allowed, false)
        XCTAssertNil(result["removed-device"])
        XCTAssertEqual(result["active-device"]?.allowed, true)
    }

    private func tabIDs(_ layout: AccountLayout) -> [String] {
        layout.workspaces.flatMap(\.groups).flatMap(\.tabs).map(\.id)
    }

    private var backups: [String] {
        get throws {
            try FileManager.default.contentsOfDirectory(atPath: folder.path)
                .filter { $0.hasPrefix("workspace-state.json.account-backup-") }
        }
    }

    func testAnEmptyStoreOnALinkedAccountPushesNothingAndIsFilledFromIt() async throws {
        let account = AccountLayout(workspaces: [workspace("Shared", tabs: [tab()])])
        let layouts = FakeLayouts(account)
        let store = try makeStore()

        await makeSync(store, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces, account.workspaces)
        XCTAssertTrue(store.workspaces.contains { $0.title == "Shared" })
    }

    func testTheFirstMacFillsAnEmptyAccountAfterBackingUp() async throws {
        let store = try makeStore()
        try store.createWorkspace(title: "Mine")
        try store.flush()
        let original = try Data(contentsOf: storeURL)
        let layouts = FakeLayouts()

        await makeSync(store, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.title).sorted(), ["Mine", "Workspace"])
        XCTAssertEqual(after.servers.map(\.id), ["mac"])
        XCTAssertEqual(tabIDs(after).count, 2)
        XCTAssertEqual(try backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(backups[0])), original)
    }

    func testAServerRenamedElsewhereKeepsItsNameWhenThisMacPushes() async throws {
        let renamed = AccountLayout.Server(id: "mac", name: "Study", platform: "macos", signingKey: "old")
        let layouts = FakeLayouts(AccountLayout(servers: [renamed]))
        let store = try makeStore()
        try store.createWorkspace(title: "Mine")

        await makeSync(store, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.servers.map(\.name), ["Study"])
        XCTAssertEqual(after.servers.map(\.signingKey), ["key"])
    }

    func testTenFailingCyclesLeaveTheOneBackupWithTheOriginalBytes() async throws {
        let store = try makeStore()
        try store.createWorkspace(title: "Original")
        try store.flush()
        let original = try Data(contentsOf: storeURL)
        let layouts = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [tab()])]))
        applyFails = true

        for cycle in 0..<10 {
            await makeSync(store, layouts).sync()
            try store.createWorkspace(title: "Later \(cycle)")
            try store.flush()
        }

        XCTAssertEqual(try backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(backups[0])), original)
    }

    func testNothingIsSyncedWhenTheBackupCannotBeMade() async throws {
        let store = try makeStore()
        let layouts = FakeLayouts()
        let sync = makeSync(store, layouts)
        try FileManager.default.removeItem(at: storeURL)
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)

        await sync.sync()

        let edits = await layouts.edits
        XCTAssertEqual(edits, 0)
    }

    func testTheFirstSyncNeedsTheRealAccountCopy() async throws {
        let store = try makeStore()
        let layouts = FakeLayouts()
        await layouts.failRefresh()

        await makeSync(store, layouts).sync()

        let edits = await layouts.edits
        XCTAssertEqual(edits, 0)
    }

    func testATabThatDidNotLoadStaysInTheAccount() async throws {
        let first = try makeStore()
        let workspaceID = first.selectedWorkspaceID
        let group = first.selectedWorkspace.orderedGroups[0]
        try first.addTab(to: workspaceID, tabGroupID: group.id, content: .terminal(TerminalSession()))
        let layouts = FakeLayouts()
        await makeSync(first, layouts).sync()
        try first.flush()
        let ids = tabIDs(await layouts.layout)
        XCTAssertEqual(ids.count, 2)

        // The second tab can no longer be decoded.
        var text = try String(contentsOf: storeURL, encoding: .utf8)
        let marker = try XCTUnwrap(text.range(of: ids[1].lowercased()))
        let type = try XCTUnwrap(text.range(of: "\"terminal\"", range: marker.upperBound..<text.endIndex)
            ?? text.range(of: "\"terminal\"", options: .backwards))
        text.replaceSubrange(type, with: "\"hologram\"")
        try Data(text.utf8).write(to: storeURL)
        let damaged = try makeStore()
        XCTAssertGreaterThan(damaged.loadReport.droppedElementCount, 0)
        XCTAssertEqual(damaged.selectedWorkspace.allTabs.count, 1)

        await makeSync(damaged, layouts).sync()

        let kept = tabIDs(await layouts.layout)
        XCTAssertEqual(kept, ids)
        XCTAssertEqual(damaged.selectedWorkspace.allTabs.count, 2)
    }

    func testClosingOneTabRemovesExactlyThatTab() async throws {
        let unknown = tab(kind: .init(rawValue: "hologram"))
        let kept = tab(), closed = tab()
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        let layouts = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [kept, closed, unknown]), other]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let shared = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" })
        let group = shared.orderedGroups[0]
        XCTAssertEqual(group.tabs.count, 2)
        let before = tabIDs(await layouts.layout)

        try store.closeTab(workspaceID: shared.id, tabGroupID: group.id, tabID: group.tabs[1].id)
        await sync.sync()

        let after = tabIDs(await layouts.layout)
        XCTAssertEqual(after, before.filter { $0 != closed.id })
    }

    func testDeniedSharingPreservesSeparateBrowserStores() async throws {
        let profiles = [UUID(), UUID()]
        let tabs = profiles.map { id in
            var browser = tab(kind: .browser)
            browser.url = "https://example.test"
            browser.profileID = id.uuidString
            return browser
        }
        var shared = workspace("Shared", tabs: tabs)
        shared.browserPolicies["mac"] = .init(allowed: false, profileID: profiles[0].uuidString)
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let imported = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" })
        XCTAssertEqual(imported.allTabs.compactMap { $0.browserSession?.profile?.persistentStoreID }, profiles)
    }

    func testATabClosedElsewhereClosesHereAndOneAddedElsewhereAttaches() async throws {
        let first = tab(), second = tab()
        let shared = workspace("Shared", tabs: [first, second])
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let pane = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" }?.allTabs.first?.paneID)
        let session = UUID()
        let added = tab(session: session)
        let remote = tab(server: "linux", session: UUID())
        released = []

        await layouts.change { layout in
            let index = layout.workspaces.firstIndex { $0.id == shared.id }!
            layout.workspaces[index].groups[0].tabs = [first, added, remote]
        }
        await sync.sync()

        let tabs = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" }).allTabs
        XCTAssertEqual(tabs.map { $0.id.rawValue.uuidString }, [first.id, added.id, remote.id])
        XCTAssertEqual(tabs[0].paneID, pane)
        XCTAssertEqual(released.map { $0.id.rawValue.uuidString }, [second.id])
        XCTAssertEqual(adopted[try XCTUnwrap(tabs[1].terminalSession).id], session)
        XCTAssertEqual(tabs[2].serverID, "linux")
        XCTAssertEqual(tabs[2].serverSessionID, remote.sessionID)
        XCTAssertNil(adopted[try XCTUnwrap(tabs[2].terminalSession).id])
    }

    func testAChangeHereKeepsWhatThisVersionDoesNotKnow() async throws {
        let unknown = tab(kind: .init(rawValue: "hologram"))
        var shared = workspace("Shared", tabs: [tab(), unknown])
        shared.unknownFields = try JSONDecoder().decode(
            AccountLayout.self, from: Data(#"{"version":1,"later":true}"#.utf8)).unknownFields
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" })

        try store.splitTabGroup(workspaceID: local.id, tabGroupID: local.orderedGroups[0].id, edge: .right)
        try store.renameWorkspace(local.id, title: "Renamed")
        await sync.sync()

        let after = await layouts.layout
        let written = try XCTUnwrap(after.workspaces.first { $0.id == shared.id })
        XCTAssertEqual(written.title, "Renamed")
        XCTAssertEqual(written.unknownFields, shared.unknownFields)
        XCTAssertEqual(written.groups.count, 2)
        XCTAssertTrue(written.groups[0].tabs.contains(unknown))
        XCTAssertEqual(Set(written.layout.groupIDs), Set(written.groups.map(\.id)))
    }

    /// Which workspaces of the account hold the tab.
    private func places(of tab: AccountLayout.Tab, in layout: AccountLayout) -> [String] {
        layout.workspaces.filter { $0.groups.flatMap(\.tabs).contains { $0.id.uppercased() == tab.id.uppercased() } }
            .map(\.title)
    }

    private func move(_ tab: AccountLayout.Tab, to title: String, _ layouts: FakeLayouts) async {
        await layouts.change { layout in
            for index in layout.workspaces.indices {
                for group in layout.workspaces[index].groups.indices {
                    layout.workspaces[index].groups[group].tabs.removeAll { $0.id == tab.id }
                }
            }
            if let index = layout.workspaces.firstIndex(where: { $0.title == title }) {
                layout.workspaces[index].groups[0].tabs.append(tab)
            }
        }
    }

    func testAChangeHereDoesNotPutBackATabAnotherDeviceMovedAway() async throws {
        let moved = tab()
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        let layouts = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [moved, tab()]), other]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try shared(store)

        await move(moved, to: "Other", layouts)
        try store.splitTabGroup(workspaceID: local.id, tabGroupID: local.orderedGroups[0].id, edge: .right)
        await sync.sync()

        let after = await layouts.layout
        XCTAssertEqual(places(of: moved, in: after), ["Other"])
        XCTAssertFalse(try shared(store).allTabs.contains { $0.id.rawValue.uuidString == moved.id })
    }

    func testAWorkspaceDeletedElsewhereIsNotBroughtBackByAChangeHere() async throws {
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        let shared = workspace("Shared", tabs: [tab()])
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared, other]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try XCTUnwrap(store.workspaces.first { $0.title == "Shared" })

        await layouts.change { $0.workspaces.removeAll { $0.id == shared.id } }
        try store.renameWorkspace(local.id, title: "Renamed")
        await sync.sync()

        let after = await layouts.layout
        XCTAssertFalse(after.workspaces.contains { $0.id == shared.id })
        XCTAssertFalse(store.workspaces.contains { $0.id == local.id })
    }

    func testDeletingAWorkspaceHereDeletesItInTheAccountAndOnlyIt() async throws {
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        let shared = workspace("Shared", tabs: [tab()])
        let layouts = FakeLayouts(AccountLayout(workspaces: [shared, other]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()

        try store.removeWorkspace(try XCTUnwrap(store.workspaces.first { $0.title == "Shared" }).id)
        await sync.sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.id), [other.id])
    }

    func testAChangeSentToTheAccountIsAnnouncedWithItsRevision() async throws {
        let layouts = FakeLayouts()
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        var sent: [Int64] = []
        sync.onSent = { sent.append($0) }

        await sync.sync()
        await sync.sync()

        XCTAssertEqual(sent, [1])
    }

    func testARemovalMadeBeforeTheFirstSyncFinishesStaysRemoved() async throws {
        let store = try makeStore()
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        let layouts = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [tab()]), other]))
        let mine = try store.createWorkspace(title: "Mine")
        applyFails = true
        let first = makeSync(store, layouts)
        await first.sync()
        // The pass never finished, so nothing was taken from the account; this Mac's own
        // workspace reached it before that.
        let sent = await layouts.layout
        XCTAssertTrue(sent.workspaces.contains { $0.id == mine.rawValue.uuidString })
        let own = try XCTUnwrap(store.workspaces.first { $0.id == mine })
        applyFails = false
        try store.removeWorkspace(own.id)

        let second = makeSync(store, layouts)
        await second.sync()

        let after = await layouts.layout
        XCTAssertFalse(after.workspaces.contains { $0.id == own.id.rawValue.uuidString })
        XCTAssertFalse(store.workspaces.contains { $0.id == own.id })
    }

    func testWhatAnUnfinishedFirstSyncSentStaysRemovedWhenRemovedElsewhere() async throws {
        let store = try makeStore()
        let mine = try store.createWorkspace(title: "Mine")
        let layouts = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [tab()])]))
        applyFails = true
        let first = makeSync(store, layouts)
        await first.sync()
        await layouts.change { $0.workspaces.removeAll { $0.id == mine.rawValue.uuidString } }
        applyFails = false

        let second = makeSync(store, layouts)
        await second.sync()

        let after = await layouts.layout
        XCTAssertFalse(after.workspaces.contains { $0.id == mine.rawValue.uuidString })
    }

    func testACloseMadeJustBeforeQuitIsSentOnTheNextLaunch() async throws {
        let (account, first, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        await makeSync(store, layouts).sync()
        let local = try shared(store)
        let group = local.orderedGroups[0]

        try store.closeTab(workspaceID: local.id, tabGroupID: group.id, tabID: group.tabs[1].id)
        try store.flush()
        let relaunched = try makeStore()
        await makeSync(relaunched, layouts).sync()

        let after = tabIDs(await layouts.layout)
        XCTAssertFalse(after.contains(account.workspaces[0].groups[0].tabs[1].id))
        XCTAssertTrue(after.contains(first.id))
        XCTAssertEqual(try shared(relaunched).allTabs.count, 1)
        XCTAssertTrue(removals.deleted.isEmpty)
    }

    /// As after Disconnect: the sync is gone while the workspace changes, and a new one follows.
    func testARenameMadeWhileNothingWasSyncingReachesTheAccount() async throws {
        let (account, _, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        await makeSync(store, layouts).sync()

        try store.renameWorkspace(try shared(store).id, title: "Renamed while away")
        try store.flush()
        await makeSync(store, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.title), ["Renamed while away"])
        XCTAssertTrue(store.workspaces.contains { $0.title == "Renamed while away" })

        // And after a relaunch, where only the saved files carry it over.
        let renamed = try XCTUnwrap(store.workspaces.first { $0.title == "Renamed while away" })
        try store.renameWorkspace(renamed.id, title: "Renamed before a restart")
        try store.flush()
        await makeSync(try makeStore(), layouts).sync()
        let relaunched = await layouts.layout
        XCTAssertEqual(relaunched.workspaces.map(\.title), ["Renamed before a restart"])
    }

    /// Runs `work` as another device would, with its own files.
    private func onAnotherDevice<T>(_ layouts: FakeLayouts,
                                    _ work: @MainActor (WorkspaceStore, AccountWorkspaceSync) async throws -> T) async throws -> T {
        let mine = folder!
        let mineRemovals = removals, mineSnippets = snippets
        folder = mine.appendingPathComponent("other-device")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            folder = mine
            removals = mineRemovals
            snippets = mineSnippets
        }
        let store = try makeStore()
        return try await work(store, makeSync(store, layouts))
    }

    func testATabASplitAndAWorkspaceClosedWhileNothingWasSyncingAreGoneEverywhere() async throws {
        let first = tab(), second = tab(), beside = tab()
        var other = workspace("Other", tabs: [tab()])
        other.order = 1
        var split = workspace("Shared", tabs: [first, second])
        let right = AccountLayout.Group(id: UUID().uuidString, tabs: [beside])
        split.layout = .split(id: UUID().uuidString, axis: .horizontal, weights: [0.5, 0.5],
                              children: [split.layout, .group(right.id)])
        split.groups.append(right)
        let layouts = FakeLayouts(AccountLayout(workspaces: [split, other]))
        let store = try makeStore()
        await makeSync(store, layouts).sync()

        let local = try shared(store)
        for closed in [second, beside] {
            let id = TabID(rawValue: try XCTUnwrap(UUID(uuidString: closed.id)))
            let group = try XCTUnwrap(try shared(store).orderedGroups.first { $0.tabs.contains { $0.id == id } })
            try store.closeTab(workspaceID: local.id, tabGroupID: group.id, tabID: id)
        }
        try store.removeWorkspace(try XCTUnwrap(store.workspaces.first { $0.title == "Other" }).id)
        try store.flush()
        await makeSync(try makeStore(), layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.title), ["Shared"])
        XCTAssertEqual(tabIDs(after), [first.id])
        XCTAssertEqual(after.workspaces[0].groups.count, 1)
        guard case .group = after.workspaces[0].layout else { return XCTFail("The split is still there") }
        let mine = try makeStore()
        XCTAssertFalse(mine.workspaces.contains { $0.title == "Other" })
        XCTAssertEqual(try shared(mine).allTabs.count, 1)
        try await onAnotherDevice(layouts) { theirs, sync in
            await sync.sync()
            XCTAssertFalse(theirs.workspaces.contains { $0.title == "Other" })
            XCTAssertEqual(try shared(theirs).allTabs.map(\.id.rawValue.uuidString), [first.id])
        }
    }

    func testATabMissingHereWithNoRemovalRecordedStaysInTheAccount() async throws {
        let (account, first, second) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        await makeSync(store, layouts).sync()

        // Gone from the saved workspaces without this app having closed it.
        let local = try shared(store)
        store.onChange = nil
        try store.closeTab(workspaceID: local.id, tabGroupID: local.orderedGroups[0].id,
                           tabID: TabID(rawValue: try XCTUnwrap(UUID(uuidString: second.id))))
        try store.flush()
        let relaunched = try makeStore()
        await makeSync(relaunched, layouts).sync()

        XCTAssertTrue(removals.deleted.isEmpty)
        let after = await layouts.layout
        XCTAssertEqual(tabIDs(after), [first.id, second.id])
        XCTAssertEqual(try shared(relaunched).allTabs.count, 2)
    }

    func testChangesOnBothSidesWhileDisconnectedHaveOneResultAndNothingTwice() async throws {
        let (account, first, second) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        await makeSync(store, layouts).sync()

        // Here: renamed, and the second tab moved out into a split of its own.
        let local = try shared(store)
        let moved = TabID(rawValue: try XCTUnwrap(UUID(uuidString: second.id)))
        try store.renameWorkspace(local.id, title: "Mine")
        try store.moveTabToNewGroup(workspaceID: local.id, sourceTabGroupID: local.orderedGroups[0].id,
                                    tabID: moved, beside: local.orderedGroups[0].id, edge: .right)
        try store.flush()
        // There: renamed too, and that tab closed.
        await layouts.change { layout in
            layout.workspaces[0].title = "Theirs"
            layout.workspaces[0].groups[0].tabs.removeAll { $0.id == second.id }
        }
        await makeSync(store, layouts).sync()
        await makeSync(store, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.title), ["Mine"], "The change made on this Mac wins")
        XCTAssertEqual(tabIDs(after), [first.id], "A close wins over a move, and nothing is listed twice")
        XCTAssertEqual(after.workspaces[0].groups.count, 1)
        let mine = try XCTUnwrap(store.workspaces.first { $0.title == "Mine" })
        XCTAssertEqual(mine.allTabs.map(\.id.rawValue.uuidString), [first.id])
        XCTAssertFalse(store.workspaces.contains { $0.title == "Theirs" })
    }

    /// The state file as a kill after `apply` leaves it: whatever was written before the change.
    private func syncKilledAfterApplying(_ store: WorkspaceStore, _ layouts: FakeLayouts) async throws {
        let stateFile = folder.appendingPathComponent("account-workspaces.json")
        var held: Data?
        afterApply = { held = try Data(contentsOf: stateFile) }
        await makeSync(store, layouts).sync()
        afterApply = nil
        try XCTUnwrap(held).write(to: stateFile)
    }

    func testAKillBetweenApplyingAndSavingSendsNothingStale() async throws {
        let (account, first, second) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        await makeSync(store, layouts).sync()

        let added = tab()
        await layouts.change { layout in
            layout.workspaces[0].title = "Applied"
            layout.workspaces[0].groups[0].tabs.append(added)
        }
        try await syncKilledAfterApplying(store, layouts)
        // Changed again before the next launch.
        await layouts.change { layout in
            layout.workspaces[0].title = "Newer"
            layout.workspaces[0].groups[0].tabs.removeAll { $0.id == added.id }
        }
        let relaunched = try makeStore()
        await makeSync(relaunched, layouts).sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces.map(\.title), ["Newer"])
        XCTAssertEqual(tabIDs(after), [first.id, second.id], "What was closed elsewhere is not put back")
        XCTAssertTrue(relaunched.workspaces.contains { $0.title == "Newer" })
        XCTAssertEqual(relaunched.workspaces.flatMap(\.allTabs).filter { $0.id.rawValue.uuidString == added.id }.count, 0)
    }

    func testATabMissingAfterAFailedLoadIsNotRecordedAsClosed() async throws {
        let (account, _, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        await makeSync(try makeStore(), layouts).sync()

        try FileManager.default.removeItem(at: storeURL)
        let emptied = try makeStore()
        await makeSync(emptied, layouts).sync()

        XCTAssertTrue(removals.deleted.isEmpty)
        let after = tabIDs(await layouts.layout)
        XCTAssertTrue(Set(tabIDs(account)).isSubset(of: after))
        XCTAssertEqual(try shared(emptied).allTabs.count, 2)
    }

    /// A shared tab whose pane here holds `mine`, after one sync has sent it.
    private func syncedSession(_ layouts: inout FakeLayouts?, mine: UUID)
        async throws -> (WorkspaceStore, AccountWorkspaceSync, FakeLayouts, TerminalSessionID) {
        let made = FakeLayouts(AccountLayout(workspaces: [workspace("Shared", tabs: [tab()])]))
        let store = try makeStore()
        let sync = makeSync(store, made)
        await sync.sync()
        let terminal = try XCTUnwrap(shared(store).allTabs[0].terminalSession).id
        sessions[terminal] = mine
        await sync.sync()
        released = []
        adopted = [:]
        return (store, sync, made, terminal)
    }

    private func replaceSession(_ layouts: FakeLayouts, with session: UUID) async {
        await layouts.change { layout in
            layout.workspaces[0].groups[0].tabs[0].sessionID = session.uuidString
        }
    }

    func testASessionReplacedElsewhereIsAdoptedAndTheOldOneOnlyDetached() async throws {
        var unused: FakeLayouts?
        let (store, sync, layouts, terminal) = try await syncedSession(&unused, mine: UUID())
        let theirs = UUID()
        await replaceSession(layouts, with: theirs)

        await sync.sync()

        let adoptedTerminal = try XCTUnwrap(shared(store).allTabs[0].terminalSession).id
        XCTAssertNotEqual(adoptedTerminal, terminal)
        XCTAssertEqual(adopted[adoptedTerminal], theirs)
        XCTAssertEqual(released.compactMap { $0.terminalSession?.id }, [terminal])
        sessions[adoptedTerminal] = theirs
        await sync.sync()
        let after = await layouts.layout
        XCTAssertEqual(after.workspaces[0].groups[0].tabs[0].sessionID, theirs.uuidString)
    }

    func testASessionReplacedElsewhereOnAnotherServerGetsANewPane() async throws {
        let first = UUID(), second = UUID()
        let layouts = FakeLayouts(AccountLayout(workspaces: [
            workspace("Shared", tabs: [tab(server: "linux", session: first)])]))
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let terminal = try XCTUnwrap(shared(store).allTabs[0].terminalSession).id
        released = []

        await sync.sync()
        XCTAssertEqual(try shared(store).allTabs[0].terminalSession?.id, terminal, "the same session keeps its pane")
        XCTAssertTrue(released.isEmpty)

        await replaceSession(layouts, with: second)
        await sync.sync()

        let after = try shared(store).allTabs[0]
        XCTAssertNotEqual(after.terminalSession?.id, terminal)
        XCTAssertEqual(after.serverSessionID, second.uuidString)
        XCTAssertEqual(released.compactMap { $0.terminalSession?.id }, [terminal])
        XCTAssertEqual(released.map(\.serverSessionID), [first.uuidString])
        let sent = await layouts.layout
        XCTAssertEqual(sent.workspaces[0].groups[0].tabs[0].sessionID, second.uuidString)
    }

    func testWhenBothReplacedTheSessionARunningShellHereWins() async throws {
        var unused: FakeLayouts?
        let (store, sync, layouts, terminal) = try await syncedSession(&unused, mine: UUID())
        let mine = UUID()
        sessions[terminal] = mine
        await replaceSession(layouts, with: UUID())

        await sync.sync()

        let after = await layouts.layout
        XCTAssertEqual(after.workspaces[0].groups[0].tabs[0].sessionID, mine.uuidString)
        XCTAssertEqual(try shared(store).allTabs[0].terminalSession?.id, terminal)
        XCTAssertTrue(adopted.isEmpty)
    }

    func testWhenBothReplacedAndOursHasStoppedTheirsIsAdopted() async throws {
        var unused: FakeLayouts?
        let (_, sync, layouts, terminal) = try await syncedSession(&unused, mine: UUID())
        sessions[terminal] = UUID()
        stopped = [terminal]
        let theirs = UUID()
        await replaceSession(layouts, with: theirs)

        await sync.sync()

        XCTAssertEqual(Array(adopted.values), [theirs])
    }

    func testAChangingTerminalTitleIsNotWritten() async throws {
        let (account, _, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try shared(store)
        let edits = await layouts.edits

        for step in 0..<3 {
            try store.updateTerminalAgentTitle(workspaceID: local.id, tabGroupID: local.orderedGroups[0].id,
                                               tabID: local.allTabs[0].id, agentTitle: "Working \(step)")
            await sync.sync()
        }

        let after = await layouts.edits
        XCTAssertEqual(after, edits)
    }

    func testSnippetsSyncAndOnlyARemovalHereDeletesOne() async throws {
        let kept = AccountLayout.Snippet(id: UUID().uuidString, title: "Kept", text: "a", kind: "recipe")
        let doomed = AccountLayout.Snippet(id: UUID().uuidString, title: "Doomed", text: "b")
        var account = sharedAccount().0
        account.snippets = [kept, doomed]
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        XCTAssertEqual(snippets.snippets.map(\.title), ["Kept", "Doomed"])

        snippets.remove(try XCTUnwrap(UUID(uuidString: doomed.id)))
        XCTAssertTrue(snippets.save(TerminalSnippet(title: "Mine", text: "c")))
        var renamed = snippets.snippets[0]
        renamed.title = "Renamed"
        XCTAssertTrue(snippets.save(renamed))
        await sync.sync()

        let after = await layouts.layout
        XCTAssertEqual(after.snippets.map(\.title), ["Renamed", "Mine"])
        XCTAssertEqual(after.snippets[0].kind, "recipe")
    }
}
