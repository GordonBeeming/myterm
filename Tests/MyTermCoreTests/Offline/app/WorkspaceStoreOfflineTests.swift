import Foundation
import XCTest
@testable import MyTermCore

final class WorkspaceStoreOfflineTests: WorkspaceStoreTestCase {
    func testAMutationMadeJustBeforeTheLastReferenceGoesStillReachesTheFile() throws {
        // The flush is queued for the next turn of the main run loop. A store released before
        // that turn must still be there when it comes, or the last thing the user did is lost.
        let url = temporaryURL()
        do {
            let store = try WorkspaceStore(persistenceURL: url)
            try store.renameWorkspace(store.selectedWorkspaceID, title: "Pending title")
            XCTAssertEqual(try WorkspaceStore(persistenceURL: url).selectedWorkspace.title, "Workspace")
        }

        // Queued behind the flush, so the main queue has drained past it once this runs.
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)

        XCTAssertEqual(try WorkspaceStore(persistenceURL: url).selectedWorkspace.title, "Pending title")
    }

    func testTheDeferredWriteLandsOnItsOwnWithNothingElseToCarryIt() async throws {
        let url = temporaryURL()
        let store = try WorkspaceStore(persistenceURL: url, deferredFlushInterval: 0.05)
        let workspaceID = store.selectedWorkspaceID
        let groupID = store.selectedWorkspace.focusedTabGroupID
        let tabID = try XCTUnwrap(store.selectedWorkspace.selectedTabID)

        try store.updateTerminalRecentText(
            workspaceID: workspaceID,
            tabGroupID: groupID,
            tabID: tabID,
            recentText: "eventual-output"
        )

        // Waiting for the condition rather than for a duration: a slow machine makes this test
        // slower, never wrong.
        let deadline = ContinuousClock().now.advanced(by: .seconds(10))
        while store.hasUnsavedChanges, ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertTrue(try persistedText(url).contains("eventual-output"))
    }

    func testRecentOutputIsSavedWithoutAskingViewsToRedraw() async throws {
        let url = temporaryURL()
        let store = try WorkspaceStore(persistenceURL: url, deferredFlushInterval: 0.05)
        let workspaceID = store.selectedWorkspaceID
        let groupID = store.selectedWorkspace.focusedTabGroupID
        let tabID = try XCTUnwrap(store.selectedWorkspace.selectedTabID)
        let revision = store.viewRevision

        try store.updateTerminalRecentText(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, recentText: "output-nobody-draws"
        )

        XCTAssertEqual(store.viewRevision, revision, "no view reads recent output")
        XCTAssertTrue(store.hasUnsavedChanges)
        let deadline = ContinuousClock().now.advanced(by: .seconds(10))
        while store.hasUnsavedChanges, ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertTrue(try persistedText(url).contains("output-nobody-draws"))
    }

    func testARepeatedReportRetriesASaveThatFailed() async throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("workspace-state.json")
        let store = try WorkspaceStore(persistenceURL: url, deferredFlushInterval: 0.05)
        try store.flush()
        let workspaceID = store.selectedWorkspaceID
        let groupID = store.selectedWorkspace.focusedTabGroupID
        let tabID = try XCTUnwrap(store.selectedWorkspace.selectedTabID)
        let location = URL(fileURLWithPath: "/tmp/retry", isDirectory: true)
        let failed = expectation(description: "the first write fails")
        failed.assertForOverFulfill = false
        store.onPersistenceFailure = { _ in failed.fulfill() }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }

        try store.updateTerminalWorkingDirectory(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, workingDirectory: location
        )
        await fulfillment(of: [failed], timeout: 10)
        XCTAssertTrue(store.hasUnsavedChanges)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

        try store.updateTerminalWorkingDirectory(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, workingDirectory: location
        )

        let deadline = ContinuousClock().now.advanced(by: .seconds(10))
        while store.hasUnsavedChanges, ContinuousClock().now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(store.hasUnsavedChanges)
        XCTAssertTrue(try persistedText(url).contains("retry"))
    }
}
