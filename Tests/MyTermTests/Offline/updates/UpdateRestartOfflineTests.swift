import Foundation
import MyTermCore
import XCTest
@testable import MyTerm

private actor RestartTestSleeper {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var count: Int { waiting.count }
    func wait() async { await withCheckedContinuation { waiting.append($0) } }
    func resumeFirst() { waiting.removeFirst().resume() }
}

@MainActor
final class UpdateRestartOfflineTests: UpdateRestartTestCase {
    func testScheduledRestartWaitsForAQuestionAndCanBeCancelled() async throws {
        let harness = try await harness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        harness.record(.awaitingInput, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        var restarts = 0
        model.waitToRestartAfterUpdate(restart: { restarts += 1 })
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(restarts, 0)
        XCTAssertTrue(model.waitsToRestartAfterUpdate)
        model.cancelUpdateRestart()
        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(restarts, 0)
        XCTAssertFalse(model.waitsToRestartAfterUpdate)
    }

    func testScheduledRestartRechecksNewWorkAndRestartsOnceIdle() async throws {
        let harness = try await harness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        model.waitToRestartAfterUpdate(restart: { XCTFail("Cancelled schedule must not fire") })
        model.cancelUpdateRestart()
        let restarted = expectation(description: "Restart after final turn")
        model.waitToRestartAfterUpdate(restart: { restarted.fulfill() })
        harness.record(.working, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertTrue(model.waitsToRestartAfterUpdate)
        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        await fulfillment(of: [restarted], timeout: 3)
        XCTAssertFalse(model.waitsToRestartAfterUpdate)
    }

    func testCancelledTaskCannotRestartItsReplacementAfterSleepReturns() async throws {
        let harness = try await harness()
        let model = harness.model
        let sleeper = RestartTestSleeper()
        var oldRestarted = false
        var replacementRestarted = false
        model.waitToRestartAfterUpdate(sleep: { await sleeper.wait() }, restart: { oldRestarted = true })
        let oldTask = model.updateRestartTask
        while await sleeper.count == 0 { await Task.yield() }
        model.cancelUpdateRestart()
        model.waitToRestartAfterUpdate(sleep: { await sleeper.wait() }, restart: { replacementRestarted = true })
        let replacementTask = model.updateRestartTask
        while await sleeper.count < 2 { await Task.yield() }
        await sleeper.resumeFirst()
        await oldTask?.value
        XCTAssertFalse(oldRestarted)
        XCTAssertTrue(model.waitsToRestartAfterUpdate)
        await sleeper.resumeFirst()
        await replacementTask?.value
        XCTAssertTrue(replacementRestarted)
        XCTAssertFalse(model.waitsToRestartAfterUpdate)
    }
}
