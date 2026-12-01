import XCTest

/// Drives the machine list against seeded pairings. Reading the view code is not evidence that a
/// control is hittable: the pane switcher shipped unusable once because an overlay sat on top of
/// it, and only a tap on a simulator showed that.
final class CompanionMachineListTests: XCTestCase {
    // The relay is part of the identifier because one machine reached through two relays is two
    // rows with the same host ID.
    private let blastoiseProdStar =
        "star-7C4D2A91-0000-4000-8000-000000000001-https://relay.example.test"
    private let blastoiseDevStar =
        "star-7C4D2A91-0000-4000-8000-000000000001-https://relay-dev.example.test"
    private let pikachuStar =
        "star-7C4D2A91-0000-4000-8000-000000000002-https://relay.example.test"

    @MainActor
    func testStarringAMacMovesItIntoItsOwnSection() {
        let app = launch()

        XCTAssertTrue(app.staticTexts["Macs"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Starred"].exists,
                       "Nothing is starred yet, so the list stays one plain section")

        let star = app.buttons[pikachuStar]
        XCTAssertTrue(star.waitForExistence(timeout: 5))
        XCTAssertTrue(star.isHittable, "The star must not be covered by list or navigation chrome")
        star.tap()

        XCTAssertTrue(app.staticTexts["Starred"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["All machines"].waitForExistence(timeout: 5))
        attachScreenshot(app, name: "machine-list-starred")

        expectStableCount(1, of: pikachuStar, in: app)
        app.buttons[pikachuStar].tap()
        XCTAssertFalse(app.staticTexts["Starred"].waitForExistence(timeout: 3),
                       "Unstarring the last starred Mac collapses the sections again")
    }

    /// Choosing a Mac has to advance the collapsed split view to that Mac's workspace column.
    @MainActor
    func testChoosingAMacReplacesTheListWithTheServerPicker() {
        let app = launchWorkspaceSidebarFixture()
        XCTAssertTrue(app.staticTexts["Macs"].waitForExistence(timeout: 5))

        app.staticTexts["pikachu"].tap()

        let picker = app.buttons["server-picker"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertEqual(picker.label, "Server, pikachu")
        XCTAssertFalse(app.navigationBars["Macs"].exists)
        let folder = app.buttons["workspace-folder-7C4D2A91-0000-4000-8000-000000000030"]
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        attachScreenshot(app, name: "machine-chosen")

        picker.tap()
        let other = app.buttons["blastoise · https://relay-dev.example.test"]
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        other.tap()
        XCTAssertTrue(picker.wait(for: \.label, toEqual: "Server, blastoise", timeout: 5))
        XCTAssertTrue(folder.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.navigationBars["Macs"].exists)
    }

    @MainActor
    func testWorkspaceSidebarShowsDesktopDetailsAndCollapsesFolders() {
        let app = launchWorkspaceSidebarFixture()
        let mac = app.staticTexts["pikachu"]
        XCTAssertTrue(mac.waitForExistence(timeout: 5))
        mac.tap()
        XCTAssertTrue(app.staticTexts["Projects"].waitForExistence(timeout: 5)
                      || app.buttons["Projects"].exists)
        attachScreenshot(app, name: "companion-workspace-sidebar")

        let workspace = app.descendants(matching: .any)["workspace-7C4D2A91-0000-4000-8000-000000000032"]
        let notes = app.descendants(matching: .any)["workspace-7C4D2A91-0000-4000-8000-000000000031"]
        let scratch = app.descendants(matching: .any)["workspace-7C4D2A91-0000-4000-8000-000000000033"]
        let folder = app.buttons["workspace-folder-7C4D2A91-0000-4000-8000-000000000030"]
        XCTAssertTrue(folder.waitForExistence(timeout: 5))
        XCTAssertTrue(workspace.exists)
        XCTAssertTrue(workspace.label.contains("🛠️"))
        XCTAssertEqual(workspace.value as? String, "Pinned, Agent is waiting for you")
        XCTAssertLessThan(workspace.frame.minY, notes.frame.minY)
        folder.tap()
        XCTAssertTrue(workspace.waitForNonExistence(timeout: 5))
        XCTAssertTrue(scratch.exists)
        folder.tap()
        XCTAssertTrue(workspace.waitForExistence(timeout: 5))
    }

    @MainActor
    func testRegularWidthSidebarToggleHidesAndRestoresWorkspaces() throws {
        let app = launchWorkspaceSidebarFixture()
        guard try regularWidthAvailable(in: app, marker: app.staticTexts["Choose a Mac"]) else { return }
        app.staticTexts["pikachu"].tap()

        let picker = app.buttons["server-picker"]
        guard picker.waitForExistence(timeout: 5) else {
            return XCTFail("The workspaces sidebar must be present when opening a server.")
        }
        let workspace = app.descendants(matching: .any)["workspace-7C4D2A91-0000-4000-8000-000000000032"]
        XCTAssertTrue(workspace.exists)
        workspace.tap()
        let detail = app.buttons["manage-workspace"]
        XCTAssertTrue(detail.waitForExistence(timeout: 5))

        let sidebarToggle = app.buttons.matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR identifier CONTAINS[c] %@", "sidebar", "sidebar"
        )).firstMatch
        XCTAssertTrue(sidebarToggle.wait(for: \.isHittable, toEqual: true, timeout: 5))
        sidebarToggle.tap()
        XCTAssertTrue(picker.waitForNonExistence(timeout: 5))
        XCTAssertTrue(detail.isHittable)
        attachScreenshot(app, name: "workspace-sidebar-collapsed")

        XCTAssertTrue(sidebarToggle.wait(for: \.isHittable, toEqual: true, timeout: 5))
        sidebarToggle.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        XCTAssertTrue(workspace.exists)
        XCTAssertTrue(detail.isHittable)
        attachScreenshot(app, name: "workspace-sidebar-expanded")
    }

    @MainActor
    func testRegularWidthKeepsMacSidebarBesideTheWorkspaceColumn() throws {
        let app = launch()
        let emptyWorkspace = app.staticTexts["Choose a Mac"]
        guard try regularWidthAvailable(in: app, marker: emptyWorkspace) else { return }

        XCTAssertTrue(app.navigationBars["Macs"].exists)
        XCTAssertTrue(app.staticTexts["pikachu"].exists)
        XCTAssertTrue(emptyWorkspace.exists)
        attachScreenshot(app, name: "machine-sidebar-regular-width")
    }

    @MainActor
    func testStarringOneRelaysPairingLeavesTheOtherAlone() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Macs"].waitForExistence(timeout: 5))

        let prod = app.buttons[blastoiseProdStar]
        XCTAssertTrue(prod.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons[blastoiseDevStar].exists,
                      "One machine on two relays is two rows with two independent stars")
        prod.tap()

        XCTAssertTrue(app.staticTexts["Starred"].waitForExistence(timeout: 5))
        // Waited for rather than counted on the spot. Starring moves the row between sections, and
        // mid-animation the query can see the old row and the new one, or neither.
        expectStableCount(1, of: blastoiseProdStar, in: app)
        assertStarred(true, identifier: blastoiseProdStar, named: "blastoise", in: app)
        // Existence alone proved nothing: the row keeps its identifier either way, so starring
        // both pairings would have passed. The label is what shows the other one is untouched.
        assertStarred(false, identifier: blastoiseDevStar, named: "blastoise", in: app)
    }

    /// Waits for a query to hold a count, not merely reach it.
    ///
    /// A list re-sectioning reports a row twice, then not at all, then once, so the first reading
    /// of the expected count can be the row that is still on its way out. Tapping then lands
    /// mid-animation. The count has to stay put before the test goes on.
    @MainActor
    private func expectStableCount(_ count: Int, of identifier: String, in app: XCUIApplication,
                                   holdingFor hold: TimeInterval = 0.5,
                                   timeout: TimeInterval = 10) {
        let query = app.buttons.matching(identifier: identifier)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var matchingSince: ContinuousClock.Instant?
        var observedCount: Int?
        var observations = 0
        // An accessibility query can itself consume the deadline. A matching sample
        // still needs its confirmation interval; stop after timeout if that match is lost.
        while clock.now < deadline || matchingSince != nil {
            observedCount = query.count
            observations += 1
            let now = clock.now
            if observedCount == count {
                let since = matchingSince ?? now
                matchingSince = since
                if since.duration(to: now) >= .seconds(hold) { return }
            } else {
                matchingSince = nil
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        let lastCount = observedCount.map(String.init) ?? "none"
        XCTFail("\(identifier) never held a count of \(count) for \(hold)s; last count \(lastCount) across \(observations) observations")
    }

    /// The identifier is the same whether a row is starred or not, so the label is what says which.
    @MainActor
    private func assertStarred(_ starred: Bool, identifier: String, named name: String,
                               in app: XCUIApplication) {
        let button = app.buttons[identifier]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertEqual(button.label, starred ? "Unstar \(name)" : "Star \(name)",
                       "\(identifier) should be \(starred ? "starred" : "unstarred")")
    }

    @MainActor
    func testTheSameMacOnTwoRelaysCanBeToldApartOnceRenamed() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Macs"].waitForExistence(timeout: 5))

        // Two rows, same name, different relays. That is the problem the alias solves.
        XCTAssertEqual(app.staticTexts.matching(identifier: "blastoise").count, 2)
        XCTAssertTrue(app.staticTexts["https://relay.example.test"].exists)
        XCTAssertTrue(app.staticTexts["https://relay-dev.example.test"].exists)

        app.staticTexts["blastoise"].firstMatch.press(forDuration: 1.0)
        XCTAssertTrue(app.buttons["Manage Mac"].waitForExistence(timeout: 3))
        app.buttons["Manage Mac"].tap()

        let alias = app.textFields["machine-alias"]
        guard alias.wait(for: \.isHittable, toEqual: true, timeout: 10) else {
            return XCTFail("The Mac name field must be available for editing.")
        }
        let focusedAlias = app.textFields.matching(NSPredicate(format: "hasKeyboardFocus == 1"))
            .matching(identifier: "machine-alias").firstMatch
        alias.tap()
        if !focusedAlias.waitForExistence(timeout: 3) { alias.tap() }
        guard focusedAlias.waitForExistence(timeout: 5) else {
            return XCTFail("Tapping the Mac name field must give it keyboard focus.")
        }
        alias.typeText("blastoise · prod")
        app.buttons["Done"].tap()

        XCTAssertTrue(app.staticTexts["blastoise · prod"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts.matching(identifier: "blastoise").count, 2,
                       "The Mac's own name stays on the row underneath the alias")
        attachScreenshot(app, name: "machine-list-aliased")
    }

    @MainActor
    private func launchWorkspaceSidebarFixture() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "-MyTermUITestIsolated", "1", "-MyTermUITestMachineFixture", "1",
            "-MyTermUITestWorkspaceSidebarFixture", "1", "-showsSessionInbox", "NO"
        ]
        app.launch()
        return app
    }

    @MainActor
    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-MyTermUITestIsolated", "1", "-MyTermUITestMachineFixture", "1"]
        app.launch()
        return app
    }

    @MainActor
    private func attachScreenshot(_ app: XCUIApplication, name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func regularWidthAvailable(in app: XCUIApplication, marker: XCUIElement) throws -> Bool {
        if marker.waitForExistence(timeout: 5) { return true }
        let root = app.otherElements["host-picker"]
        XCTAssertTrue(root.waitForExistence(timeout: 2), "The app root must expose its width class.")
        if root.value as? String == "regular" {
            XCTFail("A regular-width destination must keep the Mac sidebar beside the workspace column.")
            return false
        }
        throw XCTSkip("This test requires a regular-width destination.")
    }
}

extension XCUIApplication {
    @MainActor
    func createWorkspaceAndWaitForDetail() throws {
        let addMenu = buttons["Add folder or workspace"].firstMatch
        let isConnected = addMenu.wait(for: \.isHittable, toEqual: true, timeout: 20)
        _ = try XCTUnwrap(isConnected ? addMenu : nil, "The server must connect before creating a workspace.")
        let currentDetail = buttons["manage-workspace"].firstMatch
        let previousTitle = currentDetail.exists ? currentDetail.value as? String : nil
        addMenu.tap()
        buttons["Add workspace"].tap()
        let opened = buttons.matching(NSPredicate(
            format: "identifier == %@ AND value MATCHES %@ AND value != %@",
            "manage-workspace", "^Workspace [0-9]+$", previousTitle ?? ""
        )).firstMatch
        let didOpen = opened.wait(for: \.isHittable, toEqual: true, timeout: 10)
        _ = try XCTUnwrap(didOpen ? opened : nil, "Creation must open the new workspace detail.")
    }

    @MainActor
    func openPairedServer(named name: String) throws {
        let serverPicker = buttons["server-picker"]
        let serverRow = staticTexts[name].firstMatch
        let serverLabel = "Server, \(name)"
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            serverPicker.isHittable || serverRow.isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)

        if serverPicker.isHittable {
            if serverPicker.label == serverLabel { return }
            serverPicker.tap()
            let selection = buttons.matching(NSPredicate(
                format: "label == %@ OR label BEGINSWITH %@", name, "\(name) · "
            )).firstMatch
            try XCTUnwrap(selection.waitForExistence(timeout: 5) ? selection : nil,
                          "The paired server must be in the picker.").tap()
        } else {
            try XCTUnwrap(serverRow.isHittable ? serverRow : nil,
                          "The paired server must be in the chooser.").tap()
        }

        XCTAssertTrue(serverPicker.wait(for: \.label, toEqual: serverLabel, timeout: 10))
    }
}
