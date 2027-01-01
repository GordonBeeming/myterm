@testable import MyTerm
import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import XCTest

@MainActor
final class JumpPaletteModelOfflineTests: JumpPaletteModelTestCase {
    func testPageRowsArrivingKeepTheSelectedRow() async throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        model.createBrowserTab()
        let browserTab = try XCTUnwrap(model.selectedTab)
        let controller = try XCTUnwrap(browserTab.browserSession.flatMap { model.browserController(for: $0.id) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        controller.webView.loadHTMLString("<html><body><p>log on the page</p></body></html>", baseURL: nil)
        for _ in 0..<400 where controller.webView.isLoading || controller.webView.url == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        fixture.session.snapshot = "log one\nlog two\nlog three"

        model.toggleJumpPalette()
        model.setJumpPaletteText("!log")
        try await waitForRows(model) { !$0.isEmpty }
        // Terminal rows come first; select the last of them before the page rows merge in.
        let terminalCount = model.jumpPalette.rows.count
        if model.jumpPalette.isSearching {
            model.moveJumpPaletteSelection(terminalCount - 1)
        }
        let picked = model.jumpPalette.selectedRow?.id
        for _ in 0..<200 where model.jumpPalette.isSearching { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertFalse(model.jumpPalette.isSearching)
        XCTAssertTrue(model.jumpPalette.rows.contains { $0.section == .browserPages }, "page rows arrived")
        XCTAssertEqual(model.jumpPalette.selectedRow?.id, picked)
    }

    func testFindingInThePageWhileABrowserPickIsReadingWins() async throws {
        let model = try makeModel()
        model.createBrowserTab()
        let tab = try XCTUnwrap(model.selectedTab)
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == tab.id })

        model.toggleJumpPalette()
        model.setJumpPaletteText("!disk")
        model.open(JumpPaletteRow(id: "page", section: .browserPages,
                                  destination: .contentLine(item, occurrenceFromEnd: 0,
                                      line: JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)),
                                  title: "disk", subtitle: ""))
        model.requestSelectedBrowserFind()
        let theirs = try XCTUnwrap(model.browserFindRequest)
        XCTAssertNil(theirs.query)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.browserFindRequest, theirs, "the late page read must not post over ⌘F")
    }

    func testAMatchTooFarDownThePageOpensTheFindBarWithoutAPosition() async throws {
        let model = try makeModel()
        model.createBrowserTab()
        let tab = try XCTUnwrap(model.selectedTab)
        let browserID = try XCTUnwrap(tab.browserSession?.id)
        let controller = try XCTUnwrap(model.browserController(for: browserID))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        let filler = (0..<(BrowserSessionController.maximumOccurrenceSteps + 20)).map { "<p>disk \($0)</p>" }.joined()
        controller.webView.loadHTMLString("<html><body>\(filler)<p>last disk</p></body></html>", baseURL: nil)
        for _ in 0..<400 where controller.webView.isLoading || controller.webView.url == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == tab.id })

        model.toggleJumpPalette()
        model.setJumpPaletteText("!disk")
        model.open(JumpPaletteRow(id: "page", section: .browserPages,
                                  destination: .contentLine(item, occurrenceFromEnd: 0,
                                      line: JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)),
                                  title: "last disk", subtitle: ""))
        for _ in 0..<200 where model.browserFindRequest == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.browserFindRequest?.query, "disk")
        XCTAssertNil(model.browserFindRequest?.occurrence)
    }

    // MARK: - Gathering

    func testAStoppedShellsScrollbackIsStillSearchedAndNotSkipped() async throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        fixture.session.snapshot = "last build log line"
        fixture.session.isRunning = false
        fixture.session.emit(.processTerminated(exitCode: 0))
        let sessionID = try XCTUnwrap(model.selectedTab?.terminalSession?.id)
        XCTAssertNotNil(model.terminalSession(for: sessionID), "the session object outlives its shell")

        model.toggleJumpPalette()
        model.setJumpPaletteText("!build")
        try await waitForRows(model) { !$0.isEmpty }
        XCTAssertEqual(model.jumpPalette.rows.first?.title, "last build log line")
        XCTAssertEqual(model.jumpPalette.skippedTerminalCount, 0)
    }

    func testClosingThePaletteBeforeTheDebounceEndsReadsNothingAndKeepsNothing() async throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        fixture.session.snapshot = "log"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!log")
        model.dismissJumpPalette()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(model.jumpPalette.terminalSnapshot)
        XCTAssertNil(model.jumpPalette.pageTask)
        XCTAssertTrue(model.jumpPalette.rows.isEmpty)
    }

    func testAStateFilteredSearchNeverReadsPagesAndAPlainOneDoes() async throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        model.createBrowserTab()
        fixture.session.snapshot = "build log"
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .working)))

        model.toggleJumpPalette()
        model.setJumpPaletteText("!log $working ")
        try await waitForRows(model) { !$0.isEmpty }
        XCTAssertNil(model.jumpPalette.pageTask, "a state filter excludes browsers, so no page is read")
        XCTAssertFalse(model.jumpPalette.isSearching)

        model.setJumpPaletteText("!log")
        try await waitForRows(model) { !$0.isEmpty }
        for _ in 0..<200 where model.jumpPalette.isSearching { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertNotNil(model.jumpPalette.pageTask)
        XCTAssertFalse(model.jumpPalette.isSearching)

        model.dismissJumpPalette()
        XCTAssertNil(model.jumpPalette.pageTask, "nothing read outlives the presentation")
        XCTAssertNil(model.jumpPalette.terminalSnapshot)
    }

    func testBrowserContentJumpFindsTheFirstWordAtTheLinesPosition() async throws {
        let model = try makeModel()
        model.createBrowserTab()
        let tab = try XCTUnwrap(model.selectedTab)
        let browserID = try XCTUnwrap(tab.browserSession?.id)
        let controller = try XCTUnwrap(model.browserController(for: browserID))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        controller.webView.loadHTMLString(
            "<html><body><p>disk one</p><p>timeout on disk</p><p>disk disk three</p></body></html>", baseURL: nil)
        for _ in 0..<400 where controller.webView.isLoading || controller.webView.url == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == tab.id })

        model.toggleJumpPalette()
        model.setJumpPaletteText("!disk timeout")
        model.open(JumpPaletteRow(id: "page", section: .browserPages,
                                  destination: .contentLine(item, occurrenceFromEnd: 3, line: JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)),
                                  title: "timeout on disk", subtitle: ""))
        for _ in 0..<200 where model.browserFindRequest == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.browserFindRequest?.sessionID, browserID)
        XCTAssertEqual(model.browserFindRequest?.query, "disk", "the first word only")
        XCTAssertEqual(model.browserFindRequest?.occurrence, 1, "one match, in the line above, comes first")
    }

    func testBrowserContentJumpForALineThatWentAwayJustOpensTheFindBar() async throws {
        let model = try makeModel()
        model.createBrowserTab()
        let tab = try XCTUnwrap(model.selectedTab)
        let browserID = try XCTUnwrap(tab.browserSession?.id)
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == tab.id })

        model.toggleJumpPalette()
        model.setJumpPaletteText("!disk timeout")
        model.open(JumpPaletteRow(id: "page", section: .browserPages,
                                  destination: .contentLine(item, occurrenceFromEnd: 0, line: JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)),
                                  title: "timeout on disk", subtitle: ""))
        for _ in 0..<200 where model.browserFindRequest == nil { try await Task.sleep(for: .milliseconds(25)) }
        XCTAssertEqual(model.browserFindRequest?.sessionID, browserID)
        XCTAssertEqual(model.browserFindRequest?.query, "disk")
        XCTAssertNil(model.browserFindRequest?.occurrence)
    }

    func testContentSearchSeesAgentStateChangesAfterTheTextWasCached() async throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        fixture.session.snapshot = "build log line"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!log")
        try await waitForRows(model) { !$0.isEmpty }
        XCTAssertEqual(model.jumpPalette.rows.first?.state, nil)

        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .finished)))
        model.setJumpPaletteText("!log $finished ")
        try await waitForRows(model) { !$0.isEmpty }
        XCTAssertEqual(model.jumpPalette.rows.count, 1, "the cached text, filtered by the state as it is now")
        XCTAssertEqual(model.jumpPalette.rows.first?.state, .finished)
    }

    // MARK: - Helpers

    private func waitForRows(_ model: AppModel, until condition: ([JumpPaletteRow]) -> Bool) async throws {
        for _ in 0..<200 where !condition(model.jumpPalette.rows) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(model.jumpPalette.rows), "rows did not arrive")
    }
}
