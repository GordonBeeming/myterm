import XCTest

/// The regular-width workspace toolbar, driven against the split workspace fixture. It runs on
/// iPad and the iPhone Duo inner display instead of assuming regular width identifies an iPad.
final class CompanionWorkspaceToolbarTests: XCTestCase {
    private func launchWideWorkspace(conversations: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MyTermUITestIsolated", "1",
            "-MyTermUITestWorkspaceFixture", "1",
            "-MyTermUITestWorkspaceSplitLayout", "1",
            "-MyTermUITestForgetPaneSelection", "1",
        ]
        if conversations { app.launchArguments += ["-MyTermUITestWorkspaceConversations", "1"] }
        app.launch()
        return app
    }

    @MainActor
    func testWideWorkspaceShowsPanesRatherThanTheCompactSwitcher() throws {
        let app = launchWideWorkspace()
        let maximise = app.buttons["toggle-maximise-pane"]
        guard try regularWidthAvailable(in: app, marker: maximise) else { return }
        XCTAssertFalse(app.scrollViews["workspace-pane-switcher"].exists,
                       "Wide layout shows every pane, so it needs no pane switcher")
        attach(app, named: "wide-workspace-toolbar")
    }

    @MainActor
    func testSwitchingTabsOnlyChangesTheTappedPane() throws {
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = orientation }

        let app = launchWideWorkspace(conversations: true)
        let maximise = app.buttons["toggle-maximise-pane"]
        guard try regularWidthAvailable(in: app, marker: maximise, timeout: 20) else { return }
        func tab(_ title: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                             "workspace-pane-tab-", title)).firstMatch
        }
        let conversation = tab("Fast input drops")
        let terminal = tab("pane1-a")
        let neighbour = tab("pane2-b")
        let transcript = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Which reconnect", "Which reconnect")
        ).firstMatch
        XCTAssertTrue(conversation.isSelected)
        XCTAssertTrue(transcript.waitForExistence(timeout: 20))
        neighbour.tap()
        XCTAssertTrue(neighbour.isSelected)
        terminal.tap()
        XCTAssertTrue(terminal.isSelected)
        XCTAssertFalse(conversation.isSelected)
        XCTAssertFalse(transcript.exists)
        XCTAssertTrue(neighbour.isSelected)
        XCTAssertFalse(app.scrollViews["workspace-tab-overview"].exists)

        maximise.tap()
        XCTAssertTrue(terminal.isSelected)
        conversation.tap()
        XCTAssertTrue(conversation.isSelected)
        XCTAssertTrue(transcript.waitForExistence(timeout: 20))
        maximise.tap()
        XCTAssertTrue(conversation.isSelected)
        XCTAssertTrue(neighbour.isSelected)
    }

    @MainActor
    func testMaximisingCollapsesTheLayoutToOnePaneAndBack() throws {
        let app = launchWideWorkspace()
        let maximise = app.buttons["toggle-maximise-pane"]
        guard try regularWidthAvailable(in: app, marker: maximise) else { return }
        XCTAssertEqual(maximise.label, "Maximise pane")

        let panes = app.descendants(matching: .any).matching(identifier: "workspace-pane")
        XCTAssertEqual(panes.count, 3, "Three panes are laid out side by side")

        maximise.tap()
        let collapsed = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in panes.count == 1 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [collapsed], timeout: 5), .completed,
                       "Maximising leaves one pane on screen")
        XCTAssertEqual(maximise.label, "Restore panes",
                       "The control says what the next tap does")
        attach(app, named: "wide-workspace-maximised")

        maximise.tap()
        let restored = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in panes.count == 3 }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed,
                       "Restoring brings every pane back")
        XCTAssertEqual(maximise.label, "Maximise pane")
    }

    private func attach(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func regularWidthAvailable(in app: XCUIApplication, marker: XCUIElement,
                                       timeout: TimeInterval = 10) throws -> Bool {
        if marker.waitForExistence(timeout: timeout) { return true }
        let root = app.otherElements["workspace-fixture-root"]
        XCTAssertTrue(root.waitForExistence(timeout: 2), "The workspace fixture must expose its width class.")
        if root.value as? String == "regular" {
            XCTFail("A regular-width destination must expose the workspace toolbar controls.")
            return false
        }
        throw XCTSkip("This test requires a regular-width destination.")
    }
}
