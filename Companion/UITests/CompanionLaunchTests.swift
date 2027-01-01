import XCTest

final class CompanionLaunchTests: XCTestCase {
    @MainActor
    func testSignInScreenAndTerminalRendering() {
        let app = XCUIApplication()
        app.launchArguments = ["-MyTermUITestIsolated", "1"]
        app.launch()
        XCTAssertTrue(app.buttons["sign-in-passkey"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["pairing-relay-picker"].exists)
        XCTAssertFalse(app.staticTexts["sign-in-upgrade"].exists)
        attachScreenshot(app, name: "sign-in")

        app.terminate()
        app.launchArguments = ["-MyTermUITestIsolated", "1", "-MyTermUITestTerminalFixture", "1"]
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["terminal-fixture"].waitForExistence(timeout: 5))
        attachScreenshot(app, name: "terminal-renderer")
    }

    @MainActor
    func testSettingsDismissesDirectlyToWorkspaces() {
        let app = XCUIApplication()
        app.launchArguments = ["-MyTermUITestIsolated", "1", "-MyTermUITestAccountFixture", "1"]
        app.launch()
        for _ in 0..<2 {
            XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 5))
            app.buttons["open-settings"].tap()
            XCTAssertTrue(app.buttons["close-settings"].waitForExistence(timeout: 3))
            app.buttons["close-settings"].tap()
            XCTAssertTrue(app.buttons["open-settings"].waitForExistence(timeout: 3))
            XCTAssertFalse(app.buttons["close-settings"].exists)
        }
    }

    /// The log has to be reachable and shareable when nothing can connect, so it is reached from
    /// the signed-out screen.
    @MainActor
    func testDiagnosticsCanBeCollectedAndSharedWhileSignedOut() {
        let app = XCUIApplication()
        app.launchArguments = ["-MyTermUITestIsolated", "1"]
        app.launch()
        XCTAssertTrue(app.buttons["open-diagnostics"].waitForExistence(timeout: 5))
        app.buttons["open-diagnostics"].tap()

        let collect = app.switches["collect-diagnostics"]
        XCTAssertTrue(collect.waitForExistence(timeout: 5))
        XCTAssertEqual(collect.value as? String, "0")
        collect.switches.firstMatch.tap()
        XCTAssertEqual(collect.value as? String, "1")
        let share = app.descendants(matching: .any)["share-diagnostics"]
        for _ in 0..<6 where !share.exists { app.swipeUp() }
        XCTAssertTrue(share.exists)
        collect.switches.firstMatch.tap()
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
