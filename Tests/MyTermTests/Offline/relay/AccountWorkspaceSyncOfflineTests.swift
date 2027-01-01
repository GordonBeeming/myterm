import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

@MainActor
final class AccountWorkspaceSyncOfflineTests: AccountWorkspaceSyncTestCase {
    func testAChangeDuringASlowSendDoesNotCancelItAndIsSentAfterwards() async throws {
        let (account, _, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try shared(store)
        await layouts.holdNextEdit()

        try store.renameWorkspace(local.id, title: "First")
        sync.storeChanged(delay: .zero)
        try await until { await layouts.isHolding }
        try store.renameWorkspace(local.id, title: "Second")
        sync.storeChanged(delay: .zero)
        try await Task.sleep(for: .milliseconds(50))
        await layouts.release()

        try await until { await layouts.layout.workspaces.first?.title == "Second" }
        let cancelled = await layouts.editWasCancelled
        XCTAssertFalse(cancelled)
    }

    func testASyncStoppedMidwayLeavesTheWorkspacesAlone() async throws {
        let (account, _, _) = sharedAccount()
        let layouts = FakeLayouts(account)
        let store = try makeStore()
        let sync = makeSync(store, layouts)
        await sync.sync()
        let local = try shared(store)
        await layouts.holdNextEdit()

        try store.renameWorkspace(local.id, title: "Mine")
        let pass = Task { await sync.sync() }
        try await until { await layouts.isHolding }
        sync.stop()
        await layouts.change { layout in layout.workspaces.append(
            .init(id: UUID().uuidString, title: "Late", layout: .group("g"), groups: [.init(id: "g", tabs: [])])) }
        let before = store.snapshot
        await layouts.release()
        await pass.value

        XCTAssertEqual(store.snapshot, before)
    }

    private func until(_ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out")
    }
}
