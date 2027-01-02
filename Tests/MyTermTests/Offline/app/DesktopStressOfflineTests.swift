@testable import MyTerm
import AppKit
import Foundation
import MyTermCore
import XCTest

/// A gate a hung network request waits on until the test opens it.
private actor HungFetchGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

@MainActor
final class DesktopStressOfflineTests: DesktopStressTestCase {
    /// One drag update is: resolve the row's feedback, rebuild the previewed workspaces and folders,
    /// and lay the rows out again. The sidebar does that on every pointer move, so at 500 rows it
    /// has to stay linear in the row count.
    ///
    /// This is a functional guard against a quadratic regression, not a frame budget: the suite
    /// runs in parallel on loaded machines, so the bound is one only a clearly blocking
    /// implementation would reach. A frame budget belongs in a controlled benchmark.
    func testOneSidebarDragUpdateOverFiveHundredRowsIsNotQuadratic() throws {
        let (folders, workspaces) = makeLargeSidebar()
        let source = workspaces[3]
        let target = workspaces[497]
        let item = SidebarDragItem.workspace(source.id)

        // Warm once so the measurement is the steady state, not the first allocation.
        _ = SidebarDropCalculations.previewedWorkspaces(workspaces, applying: nil)

        let clock = ContinuousClock()
        let iterations = 50
        var lastRowCount = 0
        let elapsed = clock.measure {
            for _ in 0..<iterations {
                let feedback = SidebarDropCalculations.workspaceRowFeedback(
                    item,
                    target: target,
                    locationY: 18,
                    renderedHeight: 22,
                    in: workspaces
                )
                guard case .preview(let preview) = feedback else { return XCTFail("expected a preview") }
                let previewedWorkspaces = SidebarDropCalculations.previewedWorkspaces(workspaces, applying: preview)
                let previewedFolders = SidebarDropCalculations.previewedFolders(folders, applying: preview)
                lastRowCount = SidebarVisibleRows.filed(folders: previewedFolders, workspaces: previewedWorkspaces).count
            }
        }
        XCTAssertEqual(lastRowCount, 550)
        let perUpdate = elapsed / iterations
        XCTAssertLessThan(perUpdate, .milliseconds(250), "One drag update over 550 rows took \(perUpdate)")
    }

    /// The sidebar builds a `dropSession` (which re-applies the preview) once per visible row per
    /// body evaluation. Thirty visible rows on a 500-workspace list is the realistic per-frame cost.
    /// As above, the bound guards against a blocking implementation, not a frame budget.
    func testThirtyVisibleRowsRebuildingThePreviewIsNotQuadratic() {
        let (folders, workspaces) = makeLargeSidebar()
        let preview = SidebarDropPreview.workspace(
            workspaces[3].id,
            folderID: folders[49].id,
            isPinned: false,
            before: nil
        )
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<30 {
                _ = SidebarDropCalculations.previewedWorkspaces(workspaces, applying: preview)
                _ = SidebarDropCalculations.previewedFolders(folders, applying: preview)
            }
        }
        XCTAssertLessThan(elapsed, .milliseconds(250), "Thirty preview rebuilds took \(elapsed)")
    }

    func testCheckingForUpdatesWithNoNetworkDoesNotBlockTheMainThread() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "DesktopStressOfflineTests.updates.\(UUID().uuidString)"))
        let released = expectation(description: "the hung fetch is released")
        let gate = HungFetchGate()
        let updates = UpdateController(
            channel: .development,
            currentVersion: "0.1",
            upgradeRoute: .releasePage,
            defaults: defaults,
            environment: [:],
            fetch: { _ in
                await gate.wait()
                released.fulfill()
                struct Offline: Error {}
                throw Offline()
            }, configurationDirectory: noProfile()
        )
        updates.automaticallyChecks = false
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            updates: updates
        )

        // The request behind the gate never completes on its own, so a blocking implementation
        // would sit here indefinitely. The bound only has to tell "returned" from "stuck".
        let clock = ContinuousClock()
        let elapsed = clock.measure { model.checkForUpdates() }
        XCTAssertLessThan(elapsed, .seconds(1), "checkForUpdates returned in \(elapsed)")
        // Main-actor work proceeds while the request hangs.
        model.createWorkspace()
        XCTAssertEqual(model.workspaces.count, 2)
        await waitUntil("the check is in flight") { updates.status == .checking }

        await gate.open()
        await fulfillment(of: [released], timeout: 5)
        await waitUntil("the offline failure reaches the banner") { model.errorDescription != nil }
        guard case .failed = updates.status else { return XCTFail("expected the offline check to fail") }
    }

    func testANonFiniteFontSizeOverrideIsRefusedWithABannerNotACrash() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try makeModel(applicationSupportDirectory: directory)
        let workspaceID = model.store.selectedWorkspaceID
        model.setSetting(Double.nan, at: .workspace(workspaceID), global: \.fontSize, override: \.fontSize)
        // The mutation lands in memory; the coalesced write fails on the next run loop turn.
        XCTAssertNil(model.errorDescription)
        await waitUntil("the failed write reaches the banner") { model.errorDescription != nil }
        XCTAssertTrue(model.store.hasUnsavedChanges, "The store stays dirty until a writable value replaces the NaN")
        XCTAssertEqual(model.resolvedSettings(for: .workspace(workspaceID))?.fontSize, TerminalPreferences.defaultFontSize)
        XCTAssertNil(try WorkspaceStore(persistenceURL: model.store.persistenceURL).selectedWorkspace.settingsOverrides?.fontSize)
    }

    /// Waits for work the app schedules on the main actor, so a loaded machine cannot fail a test
    /// that a fixed sleep would have passed.
    fileprivate func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting until \(description)", file: file, line: line)
    }
}
