@testable import MyTerm
import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import SwiftUI
import XCTest

@MainActor
final class AppModelOfflineTests: AppModelTestCase {
    func testStartupAndWorkspaceSelectionRestoreBrowserControllersLazily() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let inactiveFirstURL = directory.appendingPathComponent("inactive-one.html")
        let inactiveSecondURL = directory.appendingPathComponent("inactive-two.html")
        try Data("<html><body>one</body></html>".utf8).write(to: inactiveFirstURL)
        try Data("<html><body>two</body></html>".utf8).write(to: inactiveSecondURL)
        let persistenceURL = MyTermChannel.development.persistenceURL(applicationSupportDirectory: directory)
        let store = try WorkspaceStore(persistenceURL: persistenceURL)
        let selectedWorkspaceID = store.selectedWorkspaceID
        let selectedGroupID = store.selectedWorkspace.focusedTabGroupID
        _ = try store.addBrowserTab(
            to: selectedWorkspaceID,
            tabGroupID: selectedGroupID,
            url: try XCTUnwrap(URL(string: "https://selected-one.example"))
        )
        _ = try store.addBrowserTab(
            to: selectedWorkspaceID,
            tabGroupID: selectedGroupID,
            url: try XCTUnwrap(URL(string: "https://selected-two.example"))
        )
        let inactiveWorkspaceID = try store.createWorkspace(title: "Inactive")
        let inactiveGroupID = store.selectedWorkspace.focusedTabGroupID
        let inactiveFirstID = try store.addBrowserTab(
            to: inactiveWorkspaceID,
            tabGroupID: inactiveGroupID,
            url: inactiveFirstURL
        )
        let inactiveSecondID = try store.addBrowserTab(
            to: inactiveWorkspaceID,
            tabGroupID: inactiveGroupID,
            url: inactiveSecondURL
        )
        let inactiveFirstSessionID = try XCTUnwrap(
            store.selectedWorkspace.tab(groupID: inactiveGroupID, tabID: inactiveFirstID)?.browserSession?.id
        )
        let inactiveSecondSessionID = try XCTUnwrap(
            store.selectedWorkspace.tab(groupID: inactiveGroupID, tabID: inactiveSecondID)?.browserSession?.id
        )
        try store.selectWorkspace(selectedWorkspaceID)
        try store.flush()

        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false
        )
        XCTAssertEqual(model.browserControllers.count, 2)
        XCTAssertNil(model.browserController(for: inactiveFirstSessionID))
        XCTAssertNil(model.browserController(for: inactiveSecondSessionID))

        model.selectWorkspace(inactiveWorkspaceID)
        let firstController = try XCTUnwrap(model.browserController(for: inactiveFirstSessionID))
        let secondController = try XCTUnwrap(model.browserController(for: inactiveSecondSessionID))
        try await waitForBrowserURL(firstController, inactiveFirstURL)
        try await waitForBrowserURL(secondController, inactiveSecondURL)
        XCTAssertEqual(firstController.webView.url, inactiveFirstURL)
        XCTAssertEqual(secondController.webView.url, inactiveSecondURL)
        model.selectWorkspace(selectedWorkspaceID)
        model.selectWorkspace(inactiveWorkspaceID)
        XCTAssertTrue(model.browserController(for: inactiveFirstSessionID) === firstController)
        XCTAssertTrue(model.browserController(for: inactiveSecondSessionID) === secondController)
    }

    func testApplicationTerminationFlushesBrowserURLAndLeavesInactiveBrowserURLWithoutController() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let firstPage = directory.appendingPathComponent("first.html")
        try Data("<html><body>first</body></html>".utf8).write(to: firstPage)

        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false
        )
        model.createBrowserTab()
        let browserTab = try XCTUnwrap(model.selectedTab)
        let browserSession = try XCTUnwrap(browserTab.browserSession)
        let controller = try XCTUnwrap(model.browserController(for: browserSession.id))
        try controller.load(url: firstPage)
        try await waitForBrowserURL(controller, firstPage)

        let activeWorkspaceID = model.store.selectedWorkspaceID
        model.createWorkspace()
        let inactiveWorkspaceID = model.store.selectedWorkspaceID
        let inactiveGroupID = model.selectedWorkspace.focusedTabGroupID
        let inactiveURL = try XCTUnwrap(URL(string: "https://inactive.example/stored"))
        let inactiveTabID = try model.store.addBrowserTab(
            to: inactiveWorkspaceID,
            tabGroupID: inactiveGroupID,
            url: inactiveURL
        )
        let inactiveSessionID = try XCTUnwrap(
            model.store.selectedWorkspace.tab(groupID: inactiveGroupID, tabID: inactiveTabID)?.browserSession?.id
        )
        model.selectWorkspace(activeWorkspaceID)
        XCTAssertNil(model.browserController(for: inactiveSessionID))

        let delegate = MyTermApplicationDelegate()
        delegate.connect(model: model)
        delegate.applicationWillTerminate(
            Notification(name: NSApplication.willTerminateNotification)
        )

        let persisted = try WorkspaceStore(
            persistenceURL: MyTermChannel.development.persistenceURL(applicationSupportDirectory: directory)
        )
        XCTAssertEqual(
            persisted.selectedWorkspace.selectedTab?.browserSession?.url,
            firstPage
        )
        XCTAssertEqual(
            persisted.workspaces.first(where: { $0.id == inactiveWorkspaceID })?.browserSessions.first?.url,
            inactiveURL
        )
    }

    private func waitForBrowserURL(
        _ controller: BrowserSessionController,
        _ expectedURL: URL
    ) async throws {
        for _ in 0..<100 {
            if controller.webView.url?.standardizedFileURL == expectedURL.standardizedFileURL {
                return
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for browser URL \(expectedURL.absoluteString)")
    }

    func testTerminalContentChangesAreCoalescedAndPersisted() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let engine = CapturingTerminalEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            terminalSnapshotDelayNanoseconds: 10_000_000
        )
        let session = try XCTUnwrap(engine.sessions.first)
        session.snapshotText = "first\nlast session id: abc"

        session.emitContentChanged()
        session.emitContentChanged()
        session.emitContentChanged()
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while session.snapshotCallCount == 0, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Extra debounced snapshots must have time to expose a failure to coalesce.
        try await Task.sleep(for: .milliseconds(80))

        XCTAssertEqual(session.snapshotCallCount, 1)
        let persistedTab = try XCTUnwrap(model.selectedWorkspace.selectedTab)
        let persistedSession = try XCTUnwrap(persistedTab.terminalSession)
        XCTAssertEqual(persistedSession.recentText, "first\nlast session id: abc")
    }

    func testTerminalSnapshotsCanBeFlushedBeforeApplicationTermination() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let engine = CapturingTerminalEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            terminalSnapshotDelayNanoseconds: 10_000_000
        )
        let session = try XCTUnwrap(engine.sessions.first)
        session.snapshotText = "last session id: before-quit"

        session.emitContentChanged()
        model.persistTerminalSnapshots()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(session.snapshotCallCount, 1)
        let persistedSession = try XCTUnwrap(
            model.selectedWorkspace.selectedTab?.terminalSession
        )
        XCTAssertEqual(persistedSession.recentText, "last session id: before-quit")
    }

    func testASessionThatNeverGoesQuietStillGetsSnapshotted() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let engine = CapturingTerminalEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            terminalSnapshotDelayNanoseconds: 100_000_000
        )
        let session = try XCTUnwrap(engine.sessions.first)
        session.snapshotText = "streaming output"

        // An agent streaming output changes content far faster than the window. A debounce would
        // restart on every change and never capture anything; a throttle records once per window.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while session.snapshotCallCount == 0, clock.now < deadline {
            session.emitContentChanged()
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertGreaterThan(session.snapshotCallCount, 0, "a continuously busy session never recorded its output")
        let persistedSession = try XCTUnwrap(
            model.selectedWorkspace.selectedTab?.terminalSession
        )
        XCTAssertEqual(persistedSession.recentText, "streaming output")
    }

    func testBrowserNewTabCallbackLeavesNoTabBehindWhenThePageCannotLoad() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let model = try makeModel(applicationSupportDirectory: directory)
        model.createBrowserTab()
        guard case .browser(let browser) = try XCTUnwrap(model.selectedTab?.content),
              let controller = model.browserController(for: browser.id) else {
            return XCTFail("Expected a browser tab and controller")
        }
        // A file page is what makes a file link trusted, so the missing file gets past that guard
        // and fails later, while the controller loads its own tab.
        let sourceFile = directory.appending(path: "source.html", directoryHint: .notDirectory)
        try Data("<html><body>source</body></html>".utf8).write(to: sourceFile)
        try controller.load(url: sourceFile)
        let sourceLoaded = try await waitUntil("the source page to become the controller's URL") {
            controller.webView.url == sourceFile
        }
        XCTAssertTrue(sourceLoaded)
        let initialTabCount = model.selectedWorkspace.tabs.count
        let missingFile = directory.appending(path: "missing.html", directoryHint: .notDirectory)

        let opened = controller.onNewTabRequest?(missingFile)

        XCTAssertEqual(opened, false)
        XCTAssertEqual(model.selectedWorkspace.tabs.count, initialTabCount)
    }

    func testTerminalTextFilesUseTheConfiguredOpenCommand() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let markdownURL = directory.appending(path: "release notes.md", directoryHint: .notDirectory)
        try Data("# Release notes\n".utf8).write(to: markdownURL)
        let captureURL = directory.appending(path: "opened-path.txt", directoryHint: .notDirectory)
        let recorderURL = directory.appending(path: "record-markdown", directoryHint: .notDirectory)
        try Data("#!/bin/sh\nprintf '%s' \"$1\" > \"$MYTERM_MARKDOWN_CAPTURE\"\n".utf8).write(to: recorderURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: recorderURL.path)
        let engine = CapturingTerminalEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true
        )
        model.updateGlobalSettings {
            $0.textFileOpenCommand = "'\(recorderURL.path)' {file}"
        }
        setenv("MYTERM_MARKDOWN_CAPTURE", captureURL.path, 1)
        defer { unsetenv("MYTERM_MARKDOWN_CAPTURE") }
        let initialTabCount = model.selectedWorkspace.tabs.count
        let resolvedSettings = try model.store.resolvedSettings(for: model.store.selectedWorkspaceID)
        XCTAssertTrue(resolvedSettings.matchesNativeTextFile(markdownURL))
        XCTAssertEqual(resolvedSettings.textFileOpenCommand, "'\(recorderURL.path)' {file}")

        try XCTUnwrap(engine.sessions.first).onEvent?(.openURL(markdownURL))

        for _ in 0..<250 where !FileManager.default.fileExists(atPath: captureURL.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(model.errorDescription)
        XCTAssertEqual(try String(contentsOf: captureURL, encoding: .utf8), markdownURL.path)
        XCTAssertEqual(model.selectedWorkspace.tabs.count, initialTabCount)
    }

    func testTextFileOpenerNonzeroExitFallsBackToExternalApplication() async throws {
        let directory = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(directory) }
        let markdownURL = directory.appending(path: "README.md", directoryHint: .notDirectory)
        try Data("# Read me\n".utf8).write(to: markdownURL)
        let engine = CapturingTerminalEngine()
        var externallyOpened = [URL]()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            textFileOpenCommandRunner: { _, _, _, completion in
                completion(127)
            },
            textFileOpenCommandAvailabilityChecker: { _ in true },
            externalFileOpener: { url in
                externallyOpened.append(url)
                return true
            }
        )
        let initialTabCount = model.selectedWorkspace.tabs.count

        try XCTUnwrap(engine.sessions.first).onEvent?(.openURL(markdownURL))
        await Task.yield()

        XCTAssertEqual(model.selectedWorkspace.tabs.count, initialTabCount)
        XCTAssertEqual(externallyOpened, [markdownURL])
        XCTAssertNil(model.errorDescription)
    }

    private func waitUntil(
        _ description: String,
        condition: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !condition() {
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}
