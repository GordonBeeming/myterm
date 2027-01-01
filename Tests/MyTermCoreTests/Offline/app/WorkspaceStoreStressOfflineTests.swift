import Foundation
import XCTest
@testable import MyTermCore

final class WorkspaceStoreStressOfflineTests: WorkspaceStoreStressTestCase {
    private func firstTerminal(in store: WorkspaceStore) throws -> (WorkspaceID, TabGroupID, TabID) {
        let workspace = store.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let tab = try XCTUnwrap(group.tabs.first)
        return (workspace.id, group.id, tab.id)
    }

    /// A burst of mutations costs one encode of the whole snapshot, not one per change. An agent
    /// that retitles its conversation is the fastest writer the store has, so it is the burst
    /// that matters. The proof is what the file holds, not a stopwatch: nothing during the burst,
    /// the last title after the flush.
    func testABurstOfTitleWritesReachesTheFileOnceAtTheFlush() throws {
        let store = try makeLargeStore()
        let (workspaceID, groupID, tabID) = try firstTerminal(in: store)
        try store.updateTerminalAgentTitle(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, agentTitle: "Before the burst"
        )
        try store.flush()
        XCTAssertFalse(store.hasUnsavedChanges)

        let iterations = 20
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            for index in 0..<iterations {
                try store.updateTerminalAgentTitle(
                    workspaceID: workspaceID,
                    tabGroupID: groupID,
                    tabID: tabID,
                    agentTitle: "Title \(index)"
                )
            }
        }
        // No write happened during the burst: the file still holds the title from before it.
        XCTAssertTrue(store.hasUnsavedChanges)
        XCTAssertEqual(titleOnDisk(store), "Before the burst")
        // A blocking detector only. Per write the burst costs a copy and a repair of the
        // snapshot, well under a millisecond, but a shared debug CI runner is noisy, so the bound
        // is loose enough that only a write per mutation (about 7 ms each) could trip it.
        XCTAssertLessThan(
            elapsed / iterations,
            .milliseconds(100),
            "One agent-title mutation on a 500-workspace store took \(elapsed / iterations); is it writing the file again?"
        )

        // The one write the run loop would make after the burst.
        try store.flush()
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertEqual(titleOnDisk(store), "Title \(iterations - 1)")
    }

    private func titleOnDisk(_ store: WorkspaceStore) -> String? {
        (try? WorkspaceStore(persistenceURL: store.persistenceURL))?.selectedWorkspace.selectedTab?.terminalSession?.agentTitle
    }
}
