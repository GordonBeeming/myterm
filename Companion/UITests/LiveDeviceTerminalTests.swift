import XCTest
import Vision

final class LiveDeviceTerminalTests: XCTestCase {
    @MainActor
    func testLivePairedTerminalInput() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYTERM_LIVE_DEVICE_TEST"] == "1",
                          "Requires an explicitly selected paired development Mac and physical device.")
        let app = XCUIApplication()
        app.launchArguments = ["-workspacePresentation", "adaptive", "-showsSessionInbox", "YES"]
        app.launch()
        let hostName = ProcessInfo.processInfo.environment["MYTERM_LIVE_HOST_NAME"] ?? "blastoise"
        try app.openPairedServer(named: hostName)
        try app.createWorkspaceAndWaitForDetail()
        let createdWorkspace = XCTAttachment(screenshot: app.screenshot())
        createdWorkspace.name = "live-created-workspace-opened-from-inbox"
        createdWorkspace.lifetime = .keepAlways
        add(createdWorkspace)
        let surface = app.descendants(matching: .any)["remote-terminal"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 15))
        let requestControl = app.buttons["Request control"].firstMatch
        XCTAssertTrue(requestControl.waitForExistence(timeout: 5))
        requestControl.tap()
        XCTAssertTrue(app.staticTexts["You have control"].firstMatch.waitForExistence(timeout: 5))
        surface.tap()
        let marker = "MYTERM_INPUT_" + String(UUID().uuidString.prefix(8))
        let encoded = marker.utf8.map { String(format: "\\%03o", $0) }.joined()
        app.typeText("printf '\(encoded)\\n'\n")
        let output = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            Self.screenContains(marker, in: app)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [output], timeout: 15), .completed,
                       "Decoded marker must return from the real Mac shell, not just keyboard echo")
        let keysToggle = app.buttons["toggle-terminal-keys"]
        XCTAssertTrue(keysToggle.exists)
        let keysWereVisible = keysToggle.label == "Hide terminal keys"
        if !keysWereVisible { keysToggle.tap() }
        XCTAssertTrue(app.buttons["Send esc"].waitForExistence(timeout: 3))
        keysToggle.tap()
        XCTAssertTrue(app.buttons["Show terminal keys"].waitForExistence(timeout: 3))
        XCTAssertFalse(app.buttons["Send esc"].exists)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "Hiding terminal keys must preserve the normal keyboard")
        let hiddenKeys = XCTAttachment(screenshot: app.screenshot())
        hiddenKeys.name = "live-terminal-keys-hidden"
        hiddenKeys.lifetime = .keepAlways
        add(hiddenKeys)
        keysToggle.tap()
        XCTAssertTrue(app.buttons["Send esc"].waitForExistence(timeout: 3))
        if !keysWereVisible { keysToggle.tap() }
        // Keep the same terminal open beyond the original 30-second control lease.
        Thread.sleep(forTimeInterval: 35)
        let renewedMarker = "MYTERM_RENEWED_" + String(UUID().uuidString.prefix(8))
        let renewedEncoded = renewedMarker.utf8.map { String(format: "\\%03o", $0) }.joined()
        app.typeText("printf '\(renewedEncoded)\\n'\n")
        let renewedOutput = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            Self.screenContains(renewedMarker, in: app)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [renewedOutput], timeout: 15), .completed,
                       "Input must remain usable after the initial control lease expires")
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "live-paired-terminal-output"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    /// On a regular-width screen the inbox stays beside the open terminal, so tapping another row
    /// replaces the terminal in place. The second session must attach rather than stay on the
    /// "Attaching terminal" placeholder.
    @MainActor
    func testSwitchingTerminalsFromTheInboxAttachesEach() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["MYTERM_LIVE_DEVICE_TEST"] == "1",
                          "Requires an explicitly selected paired development Mac.")
        let app = XCUIApplication()
        app.launchArguments = ["-workspacePresentation", "adaptive", "-showsSessionInbox", "YES"]
        app.launch()
        // A compact screen replaces the inbox with the terminal, so there is no row left to tap
        // and nothing is replaced in place.
        try XCTSkipUnless(app.windows.firstMatch.horizontalSizeClass == .regular,
                          "Needs a regular-width screen, where the inbox stays beside the terminal.")
        let hostName = ProcessInfo.processInfo.environment["MYTERM_LIVE_HOST_NAME"] ?? "blastoise"
        let host = app.staticTexts[hostName].firstMatch
        XCTAssertTrue(host.waitForExistence(timeout: 15), "Paired development host must be available")
        host.tap()

        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "session-destination-"))
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 20), "The inbox must list the Mac's sessions")
        let placeholder = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Attaching terminal")).firstMatch
        let surface = app.descendants(matching: .any)["remote-terminal"].firstMatch
        let restoring = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Restoring terminal…")).firstMatch
        // A surface exists as soon as the attach is sent, so readiness also needs the checkpoint
        // in and the screen titled for the session that was tapped. The row's label holds the
        // tab title, which the terminal screen uses as its navigation title.
        func showsAttached(_ rowLabel: String) -> XCTNSPredicateExpectation {
            XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard surface.exists, !placeholder.exists, !restoring.exists else { return false }
                return app.navigationBars.allElementsBoundByIndex.contains { bar in
                    !bar.identifier.isEmpty && !["Inbox", "Macs"].contains(bar.identifier)
                        && rowLabel.contains(bar.identifier)
                }
            }, object: nil)
        }

        // Browser rows open no terminal, so walk the rows until two terminals have opened.
        var opened: [String] = []
        let rowIDs = (0..<min(rows.count, 12)).map { rows.element(boundBy: $0).identifier }
        for rowID in rowIDs where opened.count < 2 {
            let row = app.buttons[rowID].firstMatch
            let rowLabel = row.label
            row.tap()
            // Let the old terminal leave first, so its surface cannot satisfy the check.
            Thread.sleep(forTimeInterval: 2)
            guard surface.waitForExistence(timeout: 10) || placeholder.exists else { continue }
            let result = XCTWaiter.wait(for: [showsAttached(rowLabel)], timeout: 20)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "inbox-switch-\(opened.count + 1)"
            shot.lifetime = .keepAlways
            add(shot)
            XCTAssertEqual(result, .completed,
                           "Terminal \(opened.count + 1) (\(rowID)) must attach, not stay on Attaching terminal")
            opened.append(rowID)
        }
        XCTAssertEqual(opened.count, 2, "The inbox needs two terminal sessions for this check")

        // Switch back to the first session while the second is open.
        if let first = opened.first {
            let row = app.buttons[first].firstMatch
            let rowLabel = row.label
            row.tap()
            Thread.sleep(forTimeInterval: 2)
            XCTAssertEqual(XCTWaiter.wait(for: [showsAttached(rowLabel)], timeout: 20), .completed,
                           "Returning to the first session must attach it again")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = "inbox-switch-back"
            shot.lifetime = .keepAlways
            add(shot)
        }
    }

    @MainActor
    private static func screenContains(_ marker: String, in app: XCUIApplication) -> Bool {
        guard let image = app.screenshot().image.cgImage else { return false }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            XCTFail("Could not read the device screenshot: \(error.localizedDescription)")
            return false
        }
        // Vision can split one monospace line into several observations and
        // duplicate underscores at their boundaries. The octal-only command echo
        // cannot contain the decoded random marker even after normalization.
        let recognized = request.results?.compactMap { $0.topCandidates(1).first?.string }
            .joined().filter { $0.isLetter || $0.isNumber } ?? ""
        let expected = marker.filter { $0.isLetter || $0.isNumber }
        return recognized.contains(expected)
    }

}
