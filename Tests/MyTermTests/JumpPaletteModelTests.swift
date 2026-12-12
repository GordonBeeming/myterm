@testable import MyTerm
import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import XCTest

@MainActor
final class JumpPaletteModelTests: XCTestCase {
    func testOpeningACollapsedFolderRowExpandsItAndSelectsItsFirstWorkspace() throws {
        let model = try makeModel()
        let filedID = model.store.selectedWorkspaceID
        let folderID = try model.store.createFolder(title: "Projects")
        model.moveWorkspace(filedID, to: folderID)
        model.createWorkspace()
        model.setFolderExpanded(folderID, isExpanded: false)
        XCTAssertNotEqual(model.store.selectedWorkspaceID, filedID)

        model.toggleJumpPalette()
        model.open(row(.folder(folderID, firstWorkspaceID: filedID)))

        XCTAssertTrue(try XCTUnwrap(model.folders.first { $0.id == folderID }).isExpanded)
        XCTAssertEqual(model.store.selectedWorkspaceID, filedID)
        XCTAssertFalse(model.isJumpPalettePresented)
        XCTAssertNil(model.errorDescription)
    }

    func testOpeningAnEmptyFolderRowOnlyExpandsIt() throws {
        let model = try makeModel()
        let folderID = try model.store.createFolder(title: "Empty")
        model.setFolderExpanded(folderID, isExpanded: false)
        let selectedBefore = model.store.selectedWorkspaceID

        model.toggleJumpPalette()
        model.open(row(.folder(folderID, firstWorkspaceID: nil)))

        XCTAssertTrue(try XCTUnwrap(model.folders.first { $0.id == folderID }).isExpanded)
        XCTAssertEqual(model.store.selectedWorkspaceID, selectedBefore)
        XCTAssertNil(model.errorDescription)
    }

    func testOpeningAWorkspaceRowSelectsItAndExpandsItsFolder() throws {
        let model = try makeModel()
        let filedID = model.store.selectedWorkspaceID
        let folderID = try model.store.createFolder(title: "Projects")
        model.moveWorkspace(filedID, to: folderID)
        model.createWorkspace()
        model.setFolderExpanded(folderID, isExpanded: false)

        model.toggleJumpPalette()
        model.open(row(.workspace(filedID)))

        XCTAssertEqual(model.store.selectedWorkspaceID, filedID)
        XCTAssertTrue(try XCTUnwrap(model.folders.first { $0.id == folderID }).isExpanded)
        XCTAssertFalse(model.isJumpPalettePresented)
    }

    func testPickingAnEmptyFolderGivesTheKeyboardBack() throws {
        let model = try makeModel()
        let folderID = try model.store.createFolder(title: "Empty")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let first = FocusableView(), second = FocusableView()
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        XCTAssertTrue(window.makeFirstResponder(first))

        for firstWorkspaceID in [nil, WorkspaceID()] {
            model.toggleJumpPalette(firstResponder: window.firstResponder)
            XCTAssertTrue(window.makeFirstResponder(second), "the palette's field takes focus")
            model.open(row(.folder(folderID, firstWorkspaceID: firstWorkspaceID)))
            XCTAssertTrue(window.firstResponder === first, "first workspace \(String(describing: firstWorkspaceID))")
            XCTAssertFalse(model.isJumpPalettePresented)
        }
    }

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

    func testRowsForADestinationThatNoLongerExistsDoNothing() throws {
        let model = try makeModel()
        let selectedBefore = model.store.selectedWorkspaceID

        model.toggleJumpPalette()
        model.open(row(.workspace(WorkspaceID())))
        model.toggleJumpPalette()
        model.open(row(.folder(WorkspaceFolderID(), firstWorkspaceID: nil)))

        XCTAssertEqual(model.store.selectedWorkspaceID, selectedBefore)
        XCTAssertNil(model.errorDescription)
    }

    func testOpeningATabRowRevealsTheTab() throws {
        let model = try makeModel()
        let first = model.selectedWorkspace
        let tabID = try XCTUnwrap(first.orderedGroups.first).selectedTabID
        model.createWorkspace()
        XCTAssertNotEqual(model.store.selectedWorkspaceID, first.id)

        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == tabID })
        model.toggleJumpPalette()
        model.open(row(.tab(item)))

        XCTAssertEqual(model.store.selectedWorkspaceID, first.id)
        XCTAssertEqual(model.selectedWorkspace.orderedGroups.first?.selectedTabID, tabID)
        XCTAssertFalse(model.isJumpPalettePresented)
    }

    func testPickingAStateSuggestionRewritesTheTextAndKeepsThePaletteOpen() throws {
        let model = try makeModel()
        model.toggleJumpPalette()
        model.setJumpPaletteText("build $wor")
        let suggestion = try XCTUnwrap(model.jumpPalette.rows.first)
        XCTAssertEqual(suggestion.destination, .stateSuggestion(.working))

        model.open(suggestion)

        XCTAssertTrue(model.isJumpPalettePresented)
        XCTAssertEqual(model.jumpPalette.text, "build $working ")
        XCTAssertEqual(model.jumpPalette.query.states, [.working])
    }

    func testPickingARowByNumberOpensThatRowAndIgnoresNumbersPastTheEnd() throws {
        let model = try makeModel()
        let first = model.selectedWorkspace
        let tabID = try XCTUnwrap(first.orderedGroups.first).selectedTabID
        model.recordSessionDestination(tabID)
        model.createWorkspace()
        let selectedBefore = model.store.selectedWorkspaceID

        model.toggleJumpPalette()
        let rows = model.jumpPalette.rows
        XCTAssertFalse(rows.isEmpty)
        model.pickJumpPaletteRow(at: rows.count)
        model.pickJumpPaletteRow(at: -1)
        XCTAssertTrue(model.isJumpPalettePresented)
        XCTAssertEqual(model.store.selectedWorkspaceID, selectedBefore)

        let firstRow = try XCTUnwrap(rows.first)
        guard case .tab(let item) = firstRow.destination else {
            return XCTFail("the most recent tab should lead the empty query, got \(firstRow.destination)")
        }
        model.pickJumpPaletteRow(at: 0)
        XCTAssertFalse(model.isJumpPalettePresented)
        XCTAssertEqual(model.store.selectedWorkspaceID, item.workspaceID)
        XCTAssertEqual(item.workspaceID, first.id)
    }

    func testNumberShortcutsPickPaletteRowsWhileOpenAndWorkspacesOtherwise() throws {
        let model = try makeModel()
        let firstID = model.store.selectedWorkspaceID
        model.createWorkspace()
        let secondID = model.store.selectedWorkspaceID
        XCTAssertEqual(model.numberedWorkspaces.map(\.id), [firstID, secondID])

        // With the palette open and the query matching nothing, ⌘1 has no row to pick.
        model.toggleJumpPalette()
        model.setJumpPaletteText("zzz-no-such-thing")
        XCTAssertTrue(model.jumpPalette.rows.isEmpty)
        model.handleNumberShortcut(0)
        XCTAssertEqual(model.store.selectedWorkspaceID, secondID)
        XCTAssertTrue(model.isJumpPalettePresented)

        model.dismissJumpPalette()
        model.handleNumberShortcut(0)
        XCTAssertEqual(model.store.selectedWorkspaceID, firstID)
    }

    func testTogglingTwiceClosesThePaletteAndClearsTheText() throws {
        let model = try makeModel()
        model.toggleJumpPalette()
        XCTAssertTrue(model.isJumpPalettePresented)
        model.setJumpPaletteText("something")
        XCTAssertEqual(model.jumpPalette.text, "something")

        model.toggleJumpPalette()
        XCTAssertFalse(model.isJumpPalettePresented)
        XCTAssertEqual(model.jumpPalette.text, "")
        XCTAssertTrue(model.jumpPalette.rows.isEmpty)

        model.toggleJumpPalette()
        XCTAssertEqual(model.jumpPalette.text, "")
        XCTAssertEqual(model.jumpPalette.selectedIndex, 0)
    }

    func testSelectionMovesWithinTheRows() throws {
        let model = try makeModel()
        model.createWorkspace()
        model.toggleJumpPalette()
        model.setJumpPaletteText("a")
        let count = model.jumpPalette.rows.count
        model.moveJumpPaletteSelection(-1)
        XCTAssertEqual(model.jumpPalette.selectedIndex, 0)
        model.moveJumpPaletteSelection(1000)
        XCTAssertEqual(model.jumpPalette.selectedIndex, max(0, count - 1))
    }

    // MARK: - Agent state

    func testIdleAndFinishedFindSessionsTheAttentionProjectionHides() throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .ready)))
        XCTAssertNil(model.agentAttention(forTab: fixture.tabID), "attention has no idle state")
        XCTAssertNil(model.companionWorkspaceProjection().workspaces.flatMap(\.groups).flatMap(\.tabs)
            .first { $0.id == fixture.tabID }?.agentActivity)

        model.toggleJumpPalette()
        model.setJumpPaletteText("$idle ")
        XCTAssertEqual(model.jumpPalette.rows.compactMap { row -> TabID? in
            if case .tab(let item) = row.destination { item.id } else { nil }
        }, [fixture.tabID])
        XCTAssertEqual(model.jumpPalette.rows.first?.state, .idle)
        model.setJumpPaletteText("$idle")
        XCTAssertEqual(model.jumpPalette.rows.count, 1, "No trailing space needed")

        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .finished)))
        model.markAsRead(tabID: fixture.tabID)
        XCTAssertNil(model.agentAttention(forTab: fixture.tabID), "reading clears the attention marker")
        model.setJumpPaletteText("$finished ")
        XCTAssertEqual(model.jumpPalette.rows.count, 1)
        model.setJumpPaletteText("$idle ")
        XCTAssertTrue(model.jumpPalette.rows.isEmpty)
    }

    // MARK: - Content jumps

    func testTerminalContentJumpRecountsAgainstOutputPrintedSincePicking() throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == fixture.tabID })
        let line = JumpPaletteRow(id: "content", section: .terminalOutput,
                                  destination: .contentLine(item, occurrenceFromEnd: 1, line: JumpPaletteLineIdentity(duplicatesAfter: 0, identicalLines: 1)),
                                  title: "error one", subtitle: "")

        fixture.session.snapshot = "error one\nerror two\nerror three\nerror four"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!error one")
        model.open(line)
        XCTAssertEqual(fixture.session.reveals.map(\.text), ["error"])
        XCTAssertEqual(fixture.session.reveals.map(\.occurrence), [3], "Later output adds matches after the line")

        // Replacement output with plenty of matches but not the line: nothing is guessed.
        fixture.session.snapshot = "other\nerror x\nerror y\nerror z\nerror w"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!error one")
        model.open(line)
        XCTAssertEqual(fixture.session.reveals.count, 1, "an unidentifiable line opens the tab and reveals nothing")
        XCTAssertFalse(model.isJumpPalettePresented)
    }

    func testANewIdenticalLineAfterTheSnapshotLeavesTheOlderLineUnrevealed() throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == fixture.tabID })
        fixture.session.snapshot = "error one\nnoise error\nerror one\nerror one"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!error one")
        model.open(JumpPaletteRow(id: "older", section: .terminalOutput,
                                  destination: .contentLine(item, occurrenceFromEnd: 2,
                                      line: JumpPaletteLineIdentity(duplicatesAfter: 1, identicalLines: 2)),
                                  title: "error one", subtitle: ""))
        XCTAssertTrue(fixture.session.reveals.isEmpty, "a third identical line makes the pick ambiguous")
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

    func testEqualLinesRevealTheOneThatWasPicked() throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        let item = try XCTUnwrap(SessionNavigationItem.items(in: model.companionWorkspaceProjection())
            .first { $0.id == fixture.tabID })
        fixture.session.snapshot = "error one\nnoise error\nerror one"
        model.toggleJumpPalette()
        model.setJumpPaletteText("!error one")
        model.open(JumpPaletteRow(id: "older", section: .terminalOutput,
                                  destination: .contentLine(item, occurrenceFromEnd: 2, line: JumpPaletteLineIdentity(duplicatesAfter: 1, identicalLines: 2)),
                                  title: "error one", subtitle: ""))
        XCTAssertEqual(fixture.session.reveals.map(\.occurrence), [2])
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

    func testPaletteListsFollowTheSidebarsOrderNotTheStores() throws {
        let model = try makeModel()
        let firstID = model.store.selectedWorkspaceID
        model.createWorkspace()
        let pinnedID = model.store.selectedWorkspaceID
        model.setWorkspacePinned(pinnedID, isPinned: true)
        model.createWorkspace()
        let filedID = model.store.selectedWorkspaceID
        let folderID = try model.store.createFolder(title: "Projects")
        model.moveWorkspace(filedID, to: folderID)
        XCTAssertEqual(model.workspaces.map(\.id), [firstID, pinnedID, filedID], "the store's own order")

        let expected = SidebarVisibleRows.workspaceOrder(folders: model.folders, workspaces: model.workspaces,
                                                         includingCollapsed: true).map(\.id)
        XCTAssertEqual(expected, [filedID, pinnedID, firstID])
        XCTAssertEqual(model.jumpPaletteProjection().workspaces.map(\.id), expected)
        model.toggleJumpPalette()
        let recentOrder = model.jumpPalette.rows.compactMap { row -> WorkspaceID? in
            if case .tab(let item) = row.destination { item.workspaceID } else { nil }
        }
        XCTAssertEqual(recentOrder, expected)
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

    // MARK: - Focus

    func testClosingThePaletteGivesFocusBackToWhatHadIt() throws {
        let model = try makeModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let first = FocusableView(), second = FocusableView()
        window.contentView?.addSubview(first)
        window.contentView?.addSubview(second)
        XCTAssertTrue(window.makeFirstResponder(first))

        model.toggleJumpPalette(firstResponder: window.firstResponder)
        XCTAssertTrue(window.makeFirstResponder(second), "the palette's field takes focus")
        model.toggleJumpPalette()

        XCTAssertFalse(model.isJumpPalettePresented)
        XCTAssertTrue(window.firstResponder === first)
    }

    func testEscapeFromATextFieldFocusesTheFieldNotTheSharedEditor() throws {
        let model = try makeModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        let address = NSTextField(frame: NSRect(x: 0, y: 0, width: 140, height: 22))
        let other = FocusableView(frame: NSRect(x: 150, y: 0, width: 50, height: 22))
        window.contentView?.addSubview(address)
        window.contentView?.addSubview(other)
        XCTAssertTrue(window.makeFirstResponder(address))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(editor.isFieldEditor)
        XCTAssertTrue(AppModel.focusTarget(for: editor) === address)

        model.toggleJumpPalette(firstResponder: editor)
        XCTAssertTrue(window.makeFirstResponder(other))
        model.toggleJumpPalette()

        let restored = try XCTUnwrap(window.firstResponder as? NSTextView)
        XCTAssertTrue(restored.delegate === address, "editing the address field again")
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

    func testRecentRowsListVisitedTabsBeforeAnUnvisitedOneNeedingAttention() throws {
        let fixture = try makeSessionFixture()
        let model = fixture.model
        model.createWorkspace()
        let visitedTab = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first).selectedTabID
        model.recordSessionDestination(visitedTab)
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .awaitingInput)))

        model.toggleJumpPalette()
        let ids = model.jumpPalette.rows.compactMap { row -> TabID? in
            if case .tab(let item) = row.destination { item.id } else { nil }
        }
        XCTAssertEqual(ids, [visitedTab, fixture.tabID])
    }

    // MARK: - Key equivalents

    func testOnlyThePalettesOwnAndEditingCommandKeysSurviveWhileItIsOpen() {
        typealias Keys = JumpPaletteKeyEquivalents
        func decision(_ key: String, _ flags: NSEvent.ModifierFlags = [.command]) -> Keys.Decision {
            Keys.decision(characters: key, modifiers: flags)
        }
        for key in ["k", "p", "1", "5", "9", "a", "c", "v", "x", "z", "q", "h", "m", ",", "`"] {
            XCTAssertEqual(decision(key), .allow, "⌘\(key)")
        }
        XCTAssertEqual(decision("z", [.command, .shift]), .allow)
        XCTAssertEqual(decision("\u{F702}", [.command, .numericPad, .function]), .allow, "⌘←")
        XCTAssertEqual(decision("\u{7F}"), .allow, "⌘⌫")
        for key in ["w", "f", "l", "t", "d", "n", "r", "b", "0", "i", "["] {
            XCTAssertEqual(decision(key), .swallow, "⌘\(key)")
        }
        XCTAssertEqual(decision("w", [.command, .shift]), .swallow)
        XCTAssertEqual(decision("k", [.command, .option]), .swallow)
        XCTAssertEqual(decision("1", [.command, .control]), .swallow, "⌃⌘1 is not a row pick")
        XCTAssertEqual(decision("a", [.command, .shift]), .swallow)
        XCTAssertEqual(decision("a", []), .allow, "Without ⌘ it is only typing")
        XCTAssertEqual(decision("w", [.control]), .allow)
        XCTAssertEqual(Keys.decision(characters: nil, modifiers: [.command]), .swallow)
        XCTAssertEqual(decision("1", [.control]), .swallow, "⌃1 selects a tab")
        XCTAssertEqual(decision("\t", [.control]), .swallow, "⌃Tab switches tab")
        XCTAssertEqual(decision("\t", [.control, .shift]), .swallow)
        for key in ["a", "e", "k", "n", "p", "f", "b"] {
            XCTAssertEqual(decision(key, [.control]), .allow, "⌃\(key) is Emacs-style editing")
        }
        XCTAssertEqual(decision("x", []), .allow)
        XCTAssertEqual(decision("a", [.shift]), .allow)
        // Derived from the reserved list: a chord added there is swallowed with no change here.
        let added = KeyChord(key: "j", modifiers: [.control, .option])
        XCTAssertEqual(Keys.decision(characters: "j", modifiers: [.control, .option], reserved: [added]), .swallow)
        XCTAssertEqual(Keys.decision(characters: "j", modifiers: [.control, .option], reserved: []), .allow)
    }

    // MARK: - Group jumps

    private func openPalette(sections: [JumpPaletteSection]) throws -> AppModel {
        let model = try makeModel()
        model.toggleJumpPalette()
        model.jumpPalette.rows = sections.enumerated().map { index, section in
            JumpPaletteRow(id: "row-\(index)", section: section, destination: .workspace(WorkspaceID()),
                           title: "Row \(index)", subtitle: "")
        }
        model.jumpPalette.selectedIndex = 0
        return model
    }

    func testTabJumpsToTheFirstRowOfTheNextGroupAndWraps() throws {
        // Workspaces 0-1, Terminals 2-4, Browsers 5.
        let model = try openPalette(sections: [.workspaces, .workspaces, .terminals, .terminals, .terminals, .browsers])
        let palette = model.jumpPalette

        model.moveJumpPaletteSelectionByGroup(1)
        XCTAssertEqual(palette.selectedIndex, 2, "from the first row of Workspaces to the first Terminal")
        palette.selectedIndex = 3
        model.moveJumpPaletteSelectionByGroup(1)
        XCTAssertEqual(palette.selectedIndex, 5, "from the middle of a group to the next group's first row")
        model.moveJumpPaletteSelectionByGroup(1)
        XCTAssertEqual(palette.selectedIndex, 0, "past the last group wraps to the first")
    }

    func testShiftTabJumpsToTheFirstRowOfThePreviousGroupAndWraps() throws {
        let model = try openPalette(sections: [.workspaces, .workspaces, .terminals, .terminals, .terminals, .browsers])
        let palette = model.jumpPalette

        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(palette.selectedIndex, 5, "before the first group wraps to the last group's first row")
        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(palette.selectedIndex, 2)
        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(palette.selectedIndex, 0)
        palette.selectedIndex = 4
        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(palette.selectedIndex, 0, "from the middle of Terminals to Workspaces' first row")
    }

    func testTabInASingleGroupStepsOneRowAndWraps() throws {
        let model = try openPalette(sections: [.recent, .recent, .recent])
        let palette = model.jumpPalette

        model.moveJumpPaletteSelectionByGroup(1)
        XCTAssertEqual(palette.selectedIndex, 1)
        model.moveJumpPaletteSelectionByGroup(1)
        model.moveJumpPaletteSelectionByGroup(1)
        XCTAssertEqual(palette.selectedIndex, 0, "wraps at the end")
        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(palette.selectedIndex, 2, "and at the start")
    }

    func testTabWithNoRowsDoesNothing() throws {
        let model = try makeModel()
        model.toggleJumpPalette()
        model.setJumpPaletteText("zzz-no-such-thing")
        XCTAssertTrue(model.jumpPalette.rows.isEmpty)
        model.moveJumpPaletteSelectionByGroup(1)
        model.moveJumpPaletteSelectionByGroup(-1)
        XCTAssertEqual(model.jumpPalette.selectedIndex, 0)
    }

    // MARK: - Helpers

    private func waitForRows(_ model: AppModel, until condition: ([JumpPaletteRow]) -> Bool) async throws {
        for _ in 0..<200 where !condition(model.jumpPalette.rows) {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(condition(model.jumpPalette.rows), "rows did not arrive")
    }

    private func row(_ destination: JumpPaletteRow.Destination) -> JumpPaletteRow {
        JumpPaletteRow(id: UUID().uuidString, section: .workspaces, destination: destination,
                       title: "Row", subtitle: "")
    }

    private func makeModel() throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-jump-palette-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false
        )
    }

    private struct SessionFixture {
        let model: AppModel
        let session: RecordingSession
        let tabID: TabID
    }

    private func makeSessionFixture() throws -> SessionFixture {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-jump-palette-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let engine = RecordingEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true
        )
        let group = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first)
        return SessionFixture(model: model, session: try XCTUnwrap(engine.sessions.first), tabID: group.selectedTabID)
    }
}

private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

@MainActor
private final class RecordingEngine: TerminalEngine {
    private(set) var sessions: [RecordingSession] = []

    func makeSession(configuration: TerminalSessionConfiguration) throws -> any TerminalProcessSession {
        let session = RecordingSession()
        sessions.append(session)
        return session
    }
}

@MainActor
private final class RecordingSession: TerminalProcessSession {
    var isRunning = false
    var activeForegroundProcessName: String?
    var onEvent: (@MainActor (TerminalSessionEvent) -> Void)?
    var snapshot = ""
    private(set) var reveals: [(text: String, occurrence: Int)] = []

    func terminalView() -> NSView { NSView() }
    func start() throws { isRunning = true }
    func resize(columns: Int, rows: Int) {}
    func focus() {}
    func terminate() { isRunning = false }
    func emit(_ event: TerminalSessionEvent) { onEvent?(event) }
    func revealMatch(_ text: String, occurrenceFromEnd: Int) { reveals.append((text, occurrenceFromEnd)) }
    func contentSnapshot(maximumCharacters: Int) -> String { snapshot }
}
