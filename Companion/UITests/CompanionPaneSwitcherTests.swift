import XCTest

/// The compact pane switcher driven against the workspace fixture, so the default pane, the switch,
/// and the memory of it survive a real launch without a server.
final class CompanionPaneSwitcherTests: XCTestCase {
    private func launch(forgettingPanes: Bool, splitLayout: Bool = false,
                        conversations: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MyTermUITestIsolated", "1", "-MyTermUITestWorkspaceFixture", "1"]
            + (forgettingPanes ? ["-MyTermUITestForgetPaneSelection", "1"] : [])
            + (splitLayout ? ["-MyTermUITestWorkspaceSplitLayout", "1"] : [])
            // Asking for conversations leaves the setting unset, which is how a person first meets it.
            + (conversations ? ["-MyTermUITestWorkspaceConversations", "1"] : ["-usesConversations", "NO"])
        app.launch()
        return app
    }

    private func pane(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.buttons["workspace-pane-chip-\(index)"].firstMatch
    }

    private func terminal(_ app: XCUIApplication, _ index: Int) -> XCUIElement {
        app.buttons["workspace-terminal-chip-\(index)"].firstMatch
    }

    @MainActor
    func testOpensTheFirstPaneThenRemembersTheOneTapped() throws {
        var app = launch(forgettingPanes: true)
        try requireHorizontalToolbar(in: app)
        XCTAssertTrue(pane(app, 0).waitForExistence(timeout: 10),
                      "The compact workspace shows a pane switcher")
        XCTAssertTrue(app.scrollViews["workspace-pane-switcher"].exists,
                      "The strip carries the identifier the wide-layout test asserts is absent")
        XCTAssertTrue(pane(app, 0).isSelected,
                      "A workspace this device has not opened starts at the first pane, "
                      + "even though the fixture has tabs in the third")
        XCTAssertFalse(pane(app, 2).isSelected)
        attach(XCUIScreen.main.screenshot(), named: "pane-switcher-first-pane")

        pane(app, 2).tap()
        XCTAssertTrue(pane(app, 2).isSelected, "Tapping a chip moves to that pane")
        XCTAssertFalse(pane(app, 0).isSelected)
        attach(XCUIScreen.main.screenshot(), named: "pane-switcher-third-pane")

        app.terminate()
        app = launch(forgettingPanes: false)
        XCTAssertTrue(pane(app, 2).waitForExistence(timeout: 10))
        XCTAssertTrue(pane(app, 2).isSelected, "The chosen pane is still chosen after a relaunch")
        XCTAssertFalse(pane(app, 0).isSelected)
    }

    @MainActor
    func testSwitchesTerminalsInsideTheSelectedPane() throws {
        let app = launch(forgettingPanes: true)
        try requireHorizontalToolbar(in: app)
        XCTAssertTrue(terminal(app, 0).waitForExistence(timeout: 10),
                      "A pane holding more than one terminal shows them as a second row")
        XCTAssertTrue(terminal(app, 0).isSelected)

        terminal(app, 1).tap()
        XCTAssertTrue(terminal(app, 1).isSelected, "Tapping a terminal chip moves to that terminal")
        XCTAssertFalse(terminal(app, 0).isSelected)
        XCTAssertTrue(pane(app, 0).isSelected, "Switching terminals stays inside the same pane")
        attach(XCUIScreen.main.screenshot(), named: "pane-switcher-second-terminal")
    }

    @MainActor
    func testEvidenceOverview() throws {
        let app = launch(forgettingPanes: true, splitLayout: true, conversations: true)
        let picker = app.buttons["workspace-terminal-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 20))
        picker.tap()
        XCTAssertTrue(app.scrollViews["workspace-tab-overview"].waitForExistence(timeout: 10))
        attach(XCUIScreen.main.screenshot(), named: "tab-overview")
    }

    @MainActor
    func testEvidenceConversation() throws {
        let app = launch(forgettingPanes: true, splitLayout: true, conversations: true)
        XCTAssertTrue(transcript(in: app).waitForExistence(timeout: 20),
                      "A conversation tab opens to its transcript")
        attach(XCUIScreen.main.screenshot(), named: "workspace-conversation")
    }

    @MainActor
    func testTheNewBlockLaysOutThreeSlices() throws {
        let app = launch(forgettingPanes: true, splitLayout: true, conversations: true)
        let overview = openOverview(in: app)
        let conversation = app.buttons["New conversation in pane 1"].firstMatch
        let terminal = app.buttons["New terminal in pane 1"].firstMatch
        let browser = app.buttons["New browser in pane 1"].firstMatch
        for _ in 0..<4 where !browser.isHittable { overview.swipeUp() }
        XCTAssertTrue(browser.waitForExistence(timeout: 5))

        XCTAssertLessThan(conversation.frame.minY, terminal.frame.minY)
        XCTAssertEqual(conversation.frame.width, terminal.frame.width, accuracy: 1)
        XCTAssertGreaterThan(browser.frame.minX, conversation.frame.maxX)
        XCTAssertEqual(browser.frame.width / (conversation.frame.width + browser.frame.width), 0.3, accuracy: 0.02)
        XCTAssertEqual(browser.frame.height, terminal.frame.maxY - conversation.frame.minY, accuracy: 1)
        for slice in [conversation, terminal, browser] {
            XCTAssertGreaterThanOrEqual(min(slice.frame.width, slice.frame.height), 44)
        }
    }

    @MainActor
    func testNewConversationReachesAComposer() throws {
        let app = launch(forgettingPanes: true, splitLayout: true, conversations: true)
        let overview = openOverview(in: app)
        let button = app.buttons["New conversation in pane 1"].firstMatch
        for _ in 0..<4 where !button.isHittable { overview.swipeUp() }
        button.tap()
        // The fixture's account has two servers, so the new conversation asks which one.
        let server = app.buttons["Studio Mac"].firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 5))
        server.tap()

        XCTAssertTrue(overview.waitForNonExistence(timeout: 10))
        let composer = app.descendants(matching: .any).matching(NSPredicate(
            format: "elementType == %d OR elementType == %d",
            XCUIElement.ElementType.textField.rawValue, XCUIElement.ElementType.textView.rawValue)).firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 10), "A new conversation tab has a composer")
        XCTAssertFalse(transcript(in: app).exists, "The new tab is on screen, not the one already there")
    }

    @MainActor
    private func openOverview(in app: XCUIApplication) -> XCUIElement {
        let picker = app.buttons["workspace-terminal-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 20))
        XCTAssertTrue(transcript(in: app).waitForExistence(timeout: 20), "The fixture's conversation has loaded")
        picker.tap()
        let overview = app.scrollViews["workspace-tab-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 10))
        return overview
    }

    @MainActor
    private func transcript(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            // The transcript opens at its end, where the question card is; earlier messages are lazy.
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                  "Which reconnect", "Which reconnect"))
            .firstMatch
    }

    @MainActor
    func testDuoOuterDisplayUsesOnlyTheToolbarPicker() throws {
        let app = launch(forgettingPanes: true, splitLayout: true)
        let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        guard min(screen.width, screen.height) == 1398, max(screen.width, screen.height) == 2034 else {
            throw XCTSkip("Requires the iPhone Duo outer display.")
        }

        let picker = app.buttons["workspace-terminal-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertTrue(picker.isHittable)
        XCTAssertEqual(picker.label, "Switch panes and tabs, pane1-a")
        XCTAssertFalse(app.scrollViews["workspace-pane-switcher"].exists)
        XCTAssertFalse(app.scrollViews["workspace-terminal-switcher"].exists)
        attach(XCUIScreen.main.screenshot(), named: "duo-outer-workspace")

        picker.tap()
        let overview = app.scrollViews["workspace-tab-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 5))
        let tab = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "pane2-b")).firstMatch
        if !tab.isHittable { overview.swipeUp() }
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.tap()
        XCTAssertEqual(picker.label, "Switch panes and tabs, pane2-b")

        let controls = app.buttons["terminal-control-menu"].firstMatch
        XCTAssertTrue(controls.isHittable)
        controls.tap()
        XCTAssertTrue(app.buttons["Compose"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Upload image"].isEnabled)
    }

    @MainActor
    private func requireHorizontalToolbar(in app: XCUIApplication) throws {
        let picker = app.buttons["workspace-terminal-picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        if picker.label.hasPrefix("Switch panes and tabs") {
            throw XCTSkip("Requires the horizontal toolbar and its inline switcher.")
        }
    }

    private func attach(_ screenshot: XCUIScreenshot, named name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
