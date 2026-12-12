import Foundation
import XCTest
@testable import MyTermCore

final class JumpPaletteTests: XCTestCase {
    private let folderID = WorkspaceFolderID()
    private let emptyFolderID = WorkspaceFolderID()
    private let apiID = WorkspaceID()
    private let webID = WorkspaceID()
    private let looseID = WorkspaceID()

    private func tab(_ title: String, kind: RemoteTabKind = .terminal, activity: AgentActivity? = nil,
                     time: Double = 0) -> RemoteTabProjection {
        RemoteTabProjection(id: TabID(), title: title, kind: kind,
            terminalSessionID: kind == .terminal ? TerminalSessionID() : nil,
            browserURL: kind == .browser ? URL(string: "https://example.com/docs") : nil,
            workingDirectory: kind == .terminal ? URL(fileURLWithPath: "/src/service") : nil,
            agentActivity: activity, agentActivityDate: Date(timeIntervalSince1970: time))
    }

    private func workspace(_ id: WorkspaceID, _ title: String, folder: WorkspaceFolderID?,
                           tabs: [RemoteTabProjection]) -> RemoteWorkspaceItem {
        RemoteWorkspaceItem(id: id, title: title, folderID: folder, isPinned: false, color: nil, emoji: nil,
            groups: tabs.isEmpty ? [] : [RemoteTabGroupProjection(id: TabGroupID(), tabs: tabs)])
    }

    private func projection(api: [RemoteTabProjection], web: [RemoteTabProjection] = [],
                            loose: [RemoteTabProjection] = []) -> RemoteWorkspaceProjection {
        RemoteWorkspaceProjection(
            folders: [RemoteFolderProjection(id: folderID, title: "Client", color: .blue),
                      RemoteFolderProjection(id: emptyFolderID, title: "Client archive", color: .red)],
            workspaces: [workspace(apiID, "API work", folder: folderID, tabs: api),
                         workspace(webID, "Web work", folder: folderID, tabs: web),
                         workspace(looseID, "Scratch", folder: nil, tabs: loose)])
    }

    private func rows(_ text: String, in source: RemoteWorkspaceProjection,
                      recent: [TabID] = []) -> [JumpPaletteRow] {
        JumpPalette.rows(for: JumpPaletteQuery(parsing: text), in: source, recentTabIDs: recent)
    }

    private func source(_ tab: RemoteTabProjection, _ text: String) -> JumpPaletteContentSource {
        JumpPaletteContentSource(
            item: SessionNavigationItem(workspaceID: apiID, groupID: TabGroupID(), workspaceTitle: "API work",
                                        folderTitle: "Client", folderWorkspaceCount: 2, tab: tab),
            text: text)
    }

    private func content(_ text: String, _ sources: [JumpPaletteContentSource]) -> [JumpPaletteRow] {
        JumpPalette.contentRows(for: JumpPaletteQuery(parsing: text), sources: sources)
    }

    // MARK: - Parsing

    func testPlainQueryIsJumpModeWords() {
        let query = JumpPaletteQuery(parsing: "  relay   tests ")
        XCTAssertEqual(query.mode, .jump)
        XCTAssertEqual(query.words, ["relay", "tests"])
        XCTAssertTrue(query.states.isEmpty)
        XCTAssertNil(query.pendingStateToken)
        XCTAssertTrue(JumpPaletteQuery(parsing: "").isEmpty)
        XCTAssertTrue(JumpPaletteQuery(parsing: "   ").isEmpty)
    }

    func testBangSwitchesToContentsMode() {
        let query = JumpPaletteQuery(parsing: "!error timeout")
        XCTAssertEqual(query.mode, .contents)
        XCTAssertEqual(query.words, ["error", "timeout"])
        XCTAssertEqual(JumpPaletteQuery(parsing: "! error").words, ["error"])
        XCTAssertEqual(JumpPaletteQuery(parsing: "relay !error").mode, .jump,
                       "Only a leading bang changes the mode")
    }

    func testCompletedStateTokenMatchesByCaseInsensitivePrefix() {
        XCTAssertEqual(JumpPaletteQuery(parsing: "$w relay").states, [.working])
        XCTAssertEqual(JumpPaletteQuery(parsing: "$REPLY ").states, [.reply])
        XCTAssertEqual(JumpPaletteQuery(parsing: "$f $i ").states, [.finished, .idle])
        XCTAssertEqual(JumpPaletteQuery(parsing: "$w $working ").states, [.working], "No repeats")
        XCTAssertEqual(JumpPaletteQuery(parsing: "!$w ").states, [.working])
    }

    func testPendingStateTokenIsNotAppliedAsFilter() {
        for (text, pending, words) in [("$", "", []), ("$wo", "wo", []), ("relay $", "", ["relay"]),
                                       ("!relay $wo", "wo", ["relay"])] {
            let query = JumpPaletteQuery(parsing: text)
            XCTAssertEqual(query.pendingStateToken, pending, text)
            XCTAssertEqual(query.words, words, text)
            XCTAssertTrue(query.states.isEmpty, text)
            XCTAssertFalse(query.isEmpty, text)
        }
        let done = JumpPaletteQuery(parsing: "relay $wo ")
        XCTAssertNil(done.pendingStateToken)
        XCTAssertEqual(done.states, [.working])
    }

    func testCompletedWordNamingNoStateIsALiteralWord() {
        XCTAssertEqual(JumpPaletteQuery(parsing: "$zzz ").words, ["$zzz"])
        XCTAssertEqual(JumpPaletteQuery(parsing: "$ ").words, ["$"], "An empty prefix cannot complete")
        XCTAssertEqual(JumpPaletteQuery(parsing: "$exited ").words, ["$exited"])
        let echo = JumpPaletteQuery(parsing: "!echo $HOME ")
        XCTAssertEqual(echo.mode, .contents)
        XCTAssertEqual(echo.words, ["echo", "$HOME"])
        XCTAssertTrue(echo.states.isEmpty)
        XCTAssertNil(JumpPaletteQuery(parsing: "$zzz").pendingStateToken, "No state starts with zzz")
        XCTAssertEqual(JumpPaletteQuery(parsing: "$zzz").words, ["$zzz"])
        XCTAssertEqual(JumpPaletteQuery(parsing: "!echo $HOME").words, ["echo", "$HOME"], "No trailing space")
        XCTAssertEqual(JumpPaletteQuery(parsing: "$wo").pendingStateToken, "wo", "Could still become $working")
    }

    func testPendingWordThatSpellsAWholeStateIsAppliedWithoutASpace() {
        for token in JumpPaletteStateToken.allCases {
            let query = JumpPaletteQuery(parsing: "relay " + token.token.uppercased())
            XCTAssertEqual(query.states, [token], token.token)
            XCTAssertNil(query.pendingStateToken, token.token)
            XCTAssertEqual(query.words, ["relay"])
        }
        XCTAssertEqual(JumpPaletteQuery(parsing: "$work").pendingStateToken, "work", "A prefix still suggests")
        XCTAssertEqual(JumpPaletteQuery(parsing: "!$idle").states, [.idle])
    }

    func testStateTokenTypedWithoutASpaceFiltersRows() {
        let source = projection(api: [tab("Build", activity: .working), tab("Docs", activity: .ready)])
        XCTAssertEqual(rows("$idle", in: source).map(\.title), ["Docs"])
        XCTAssertEqual(rows("$id", in: source).map(\.title), ["Idle"], "A prefix offers the state instead")
    }

    func testLiteralDollarWordSearchesTitles() {
        let source = projection(api: [tab("echo $HOME"), tab("echo other")])
        XCTAssertEqual(rows("$HOME ", in: source).map(\.title), ["echo $HOME"])
    }

    func testCompletingReplacesOnlyThePendingWord() {
        let text = "relay $wo"
        XCTAssertEqual(JumpPaletteQuery(parsing: text).completing(.working, in: text), "relay $working ")
        XCTAssertEqual(JumpPaletteQuery(parsing: "$").completing(.idle, in: "$"), "$idle ")
        XCTAssertEqual(JumpPaletteQuery(parsing: "!$r").completing(.reply, in: "!$r"), "!$reply ")
        XCTAssertEqual(JumpPaletteQuery(parsing: "!a b $").completing(.finished, in: "!a b $"), "!a b $finished ")
    }

    func testStateTokenMapsFromActivity() {
        XCTAssertEqual(JumpPaletteStateToken(activity: .ready), .idle)
        XCTAssertEqual(JumpPaletteStateToken(activity: .awaitingInput), .reply)
        XCTAssertNil(JumpPaletteStateToken(activity: .exited))
        XCTAssertNil(JumpPaletteStateToken(activity: nil))
        XCTAssertEqual(JumpPaletteStateToken.allCases.map(\.label), ["Working", "Needs reply", "Finished", "Idle"])
        XCTAssertEqual(JumpPaletteStateToken.working.token, "$working")
    }

    // MARK: - Jump rows

    func testEmptyQueryReturnsSixRecentRowsInRecencyOrder() {
        let tabs = (0..<9).map { tab("Tab \($0)", time: Double($0)) }
        let source = projection(api: tabs)
        let recent = [tabs[5].id, tabs[2].id, tabs[8].id]
        let result = rows("", in: source, recent: recent)
        XCTAssertEqual(result.count, JumpPalette.recentLimit)
        XCTAssertEqual(result.prefix(3).map(\.title), ["Tab 5", "Tab 2", "Tab 8"])
        XCTAssertTrue(result.allSatisfy { $0.section == .recent })
    }

    func testVisitedTabsOutrankAnUnvisitedTabNeedingAttention() {
        let first = tab("First"), second = tab("Second")
        let asking = tab("Asking", activity: .awaitingInput)
        let source = projection(api: [asking, first, second])
        XCTAssertEqual(rows("", in: source, recent: [second.id, first.id]).map(\.title),
                       ["Second", "First", "Asking"], "Visits first, then the sidebar's order")
        XCTAssertEqual(rows("", in: source).map(\.title), ["Asking", "First", "Second"],
                       "With no visits the sidebar's order stands")
        XCTAssertEqual(rows("", in: source, recent: [second.id, second.id]).map(\.title),
                       ["Second", "Asking", "First"], "A repeat does not list a tab twice")
    }

    func testWordQueryGroupsInSectionOrderAndKeepsProjectionOrder() {
        let first = tab("Client build"), second = tab("Client tests")
        let page = tab("Client docs", kind: .browser)
        let source = projection(api: [page, first], web: [second])
        let result = rows("client", in: source)
        XCTAssertEqual(result.map(\.section),
                       [.folders, .folders, .workspaces, .workspaces, .terminals, .terminals, .browsers])
        XCTAssertEqual(result.map(\.title), ["Client", "Client archive", "API work", "Web work",
                                              "Client build", "Client tests", "Client docs"])
        XCTAssertEqual(result[0].titleMatch.map { String(result[0].title[$0]) }, "Client")
    }

    func testFolderRowCarriesFirstWorkspaceAndCount() throws {
        let source = projection(api: [tab("One")], web: [tab("Two")])
        let result = rows("client", in: source)
        let folder = try XCTUnwrap(result.first { $0.title == "Client" })
        XCTAssertEqual(folder.destination, .folder(folderID, firstWorkspaceID: apiID))
        XCTAssertEqual(folder.subtitle, "2 workspaces")
        let archive = try XCTUnwrap(result.first { $0.title == "Client archive" })
        XCTAssertEqual(archive.destination, .folder(emptyFolderID, firstWorkspaceID: nil))
        XCTAssertEqual(archive.subtitle, "0 workspaces")
    }

    func testWorkspaceSubtitleSummarisesCountsAndFolder() throws {
        let source = projection(api: [tab("A"), tab("B"), tab("Docs", kind: .browser)],
                                web: [tab("C")], loose: [tab("Page", kind: .browser)])
        let api = try XCTUnwrap(rows("api", in: source).first { $0.section == .workspaces })
        XCTAssertEqual(api.subtitle, "Client · 2 terminals, 1 browser")
        let web = try XCTUnwrap(rows("web", in: source).first { $0.section == .workspaces })
        XCTAssertEqual(web.subtitle, "Client · 1 terminal")
        let scratch = try XCTUnwrap(rows("scratch", in: source).first { $0.section == .workspaces })
        XCTAssertEqual(scratch.subtitle, "1 browser", "Unfiled workspaces have no folder part")
    }

    func testWorkspaceMatchesFolderTitleToo() {
        let source = projection(api: [tab("A")])
        XCTAssertTrue(rows("client api", in: source).contains { $0.title == "API work" })
    }

    func testStateFilterReturnsTerminalsOnlyAndOrsTokens() {
        let working = tab("Build", activity: .working)
        let reply = tab("Review", activity: .awaitingInput)
        let finished = tab("Docs run", activity: .finished)
        let page = tab("Build page", kind: .browser, activity: .working)
        let plain = tab("Plain")
        let source = projection(api: [working, reply, finished, page, plain])

        let one = rows("$working ", in: source)
        XCTAssertEqual(one.map(\.title), ["Build"])
        XCTAssertEqual(one.first?.section, .terminals)
        XCTAssertEqual(one.first?.state, .working)

        let both = rows("$working $reply ", in: source)
        XCTAssertEqual(Set(both.map(\.title)), ["Build", "Review"])
        XCTAssertTrue(both.allSatisfy { $0.section == .terminals })

        XCTAssertEqual(rows("$working $reply review ", in: source).map(\.title), ["Review"])
        XCTAssertEqual(rows("client $working ", in: source).map(\.title), ["Build"],
                       "Folder-name words still match through the tab's context")
        XCTAssertTrue(rows("$zzz ", in: source).isEmpty)
    }

    func testStateBadgeOnlyOnTerminalRows() throws {
        let source = projection(api: [tab("Agent", activity: .finished), tab("Page", kind: .browser, activity: .finished)])
        let result = rows("a", in: source).filter { $0.section == .terminals || $0.section == .browsers }
        XCTAssertEqual(try XCTUnwrap(result.first { $0.title == "Agent" }).state, .finished)
        XCTAssertNil(try XCTUnwrap(result.first { $0.title == "Page" }).state)
    }

    func testStateSuggestionsCountTerminalsAndNarrowByPrefix() {
        let source = projection(api: [tab("A", activity: .working), tab("B", activity: .working),
                                      tab("C", activity: .awaitingInput), tab("D"),
                                      tab("E", kind: .browser, activity: .working)])
        let all = rows("$", in: source)
        XCTAssertEqual(all.map(\.title), ["Working", "Needs reply", "Finished", "Idle"])
        XCTAssertEqual(all.map(\.subtitle), ["2 terminals", "1 terminal", "0 terminals", "0 terminals"])
        XCTAssertTrue(all.allSatisfy { $0.section == .agentState })
        XCTAssertEqual(all.first?.destination, .stateSuggestion(.working))

        XCTAssertEqual(rows("relay $f", in: source).map(\.title), ["Finished"])
        XCTAssertEqual(rows("$WO", in: source).map(\.title), ["Working"])
        XCTAssertEqual(rows("!$w", in: source).map(\.title), ["Working"], "Works in contents mode too")
        XCTAssertTrue(rows("$zzz", in: source).isEmpty, "A literal word nothing contains")
        let echo = projection(api: [tab("echo $HOME")])
        XCTAssertEqual(rows("$HOME", in: echo).map(\.title), ["echo $HOME"], "Typed without a trailing space")
    }

    func testContentsModeProducesNoJumpRows() {
        XCTAssertTrue(rows("!client", in: projection(api: [tab("Client")])).isEmpty)
        XCTAssertTrue(rows("!", in: projection(api: [tab("Client")])).isEmpty)
    }

    // MARK: - Content rows

    func testContentRowsAreNewestFirstWithOccurrenceFromEnd() throws {
        let terminal = tab("Shell")
        let text = "build ok\nerror one\nnoise\nerror two\n\nerror three  \n"
        let result = content("!error", [source(terminal, text)])
        XCTAssertEqual(result.map(\.title), ["error three", "error two", "error one"])
        XCTAssertEqual(result.map(\.destination), [
            .contentLine(try XCTUnwrap(result.first).sourceItem, occurrenceFromEnd: 0, line: identity(0, of: 1)),
            .contentLine(try XCTUnwrap(result.first).sourceItem, occurrenceFromEnd: 1, line: identity(0, of: 1)),
            .contentLine(try XCTUnwrap(result.first).sourceItem, occurrenceFromEnd: 2, line: identity(0, of: 1))])
        XCTAssertEqual(Set(result.map(\.id)).count, 3)
        XCTAssertEqual(result.first?.subtitle, "Shell · Client · API work")
        XCTAssertEqual(result.first?.section, .terminalOutput)
    }

    private func occurrences(_ rows: [JumpPaletteRow]) -> [Int] {
        rows.compactMap { row in
            if case .contentLine(_, let n, _) = row.destination { return n } else { return nil }
        }
    }

    func testOccurrenceCountsMatchesInLaterLinesEvenWhenOtherWordsDoNotMatch() {
        let text = "error disk\nerror net\nerror disk"
        let result = content("!error disk", [source(tab("Shell"), text)])
        XCTAssertEqual(result.map(\.title), ["error disk", "error disk"])
        XCTAssertEqual(occurrences(result), [0, 2], "The skipped middle line still counts")
    }

    func testOccurrenceAddsEveryMatchOnALaterLine() {
        let text = "error a\nerror error b\nERROR c"
        let result = content("!error", [source(tab("Shell"), text)])
        XCTAssertEqual(occurrences(result), [0, 1, 3], "Line two holds two matches, so line one steps over three")
    }

    func testOccurrenceCountsNonOverlappingMatches() {
        let text = "aa first\naaaa second\naa third"
        let result = content("!aa", [source(tab("Shell"), text)])
        XCTAssertEqual(occurrences(result), [0, 1, 3], "aaaa holds two non-overlapping matches")
    }

    func testContentRowsCapPerTabAndTotal() {
        let text = (0..<20).map { "hit \($0)" }.joined(separator: "\n")
        let one = content("!hit", [source(tab("Shell"), text)])
        XCTAssertEqual(one.count, JumpPalette.maximumLinesPerTab)
        XCTAssertEqual(one.first?.title, "hit 19")

        let many = (0..<20).map { source(tab("Shell \($0)"), text) }
        let all = content("!hit", many)
        XCTAssertEqual(all.count, JumpPalette.maximumContentRows)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "Ids stay unique across tabs")
    }

    func testStateFilterKeepsMatchingTerminalSourcesOnly() {
        let working = tab("Working shell", activity: .working)
        let idle = tab("Idle shell", activity: .ready)
        let page = tab("Page", kind: .browser, activity: .working)
        let sources = [source(working, "log line"), source(idle, "log line"), source(page, "log line")]
        let result = content("!$working log ", sources)
        XCTAssertEqual(result.map(\.subtitle).first?.hasPrefix("Working shell"), true)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.state, .working)
    }

    func testContentsStateFilterAloneSearchesNothing() {
        let shell = source(tab("Shell", activity: .ready), "one\n\n   \ntwo")
        XCTAssertTrue(content("!$idle ", [shell]).isEmpty)
        XCTAssertTrue(content("!$idle", [shell]).isEmpty)
        XCTAssertEqual(content("!$idle one", [shell]).map(\.title), ["one"])
    }

    func testTerminalRowsComeBeforeBrowserRows() {
        let page = tab("Page", kind: .browser)
        let shell = tab("Shell")
        let result = content("!hit", [source(page, "hit page"), source(shell, "hit shell")])
        XCTAssertEqual(result.map(\.section), [.terminalOutput, .browserPages])
        XCTAssertEqual(result.map(\.title), ["hit shell", "hit page"])
    }

    func testLongLineTitleIsCapped() {
        let result = content("!x", [source(tab("Shell"), String(repeating: "x", count: 500))])
        XCTAssertEqual(result.first?.title.count, 240)
    }

    func testContentRowsAreEmptyUnlessAFinishedContentsQuery() {
        let sources = [source(tab("Shell"), "hit")]
        XCTAssertTrue(content("hit", sources).isEmpty, "Jump mode")
        XCTAssertTrue(content("!", sources).isEmpty, "Nothing to search for")
        XCTAssertTrue(content("!hit $w", sources).isEmpty, "State still being typed")
        XCTAssertTrue(content("!hit $zzz ", sources).isEmpty, "$zzz is a word the line does not hold")
        XCTAssertEqual(content("!hit $zzz ", [source(tab("Shell"), "hit $zzz here")]).count, 1)
    }
}

extension JumpPaletteTests {
    private func identity(_ after: Int, of total: Int) -> JumpPaletteLineIdentity {
        JumpPaletteLineIdentity(duplicatesAfter: after, identicalLines: total)
    }

    func testRecountFindsTheLastEqualLineAndCountsMatchesAfterIt() {
        let text = "error one\nnoise\nerror one\nerror two  \nERROR error three\n"
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: identity(0, of: 2),
                                                     firstWord: "error", in: text), 3,
                       "The later of two equal lines, with 1 + 2 matches after it")
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "ERROR error three", identity: identity(0, of: 1),
                                                     firstWord: "error", in: text), 0)
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "error two", identity: identity(0, of: 1),
                                                     firstWord: "error", in: text), 2,
                       "Trailing whitespace does not change the line")
    }

    func testRecountSeesOutputThatArrivedAfterTheRowWasBuilt() throws {
        let before = "error one\nerror two"
        let row = try XCTUnwrap(JumpPalette.contentRows(
            for: JumpPaletteQuery(parsing: "!error"),
            sources: [source(tab("Shell"), before)]).last)
        XCTAssertEqual(row.title, "error one")
        guard case .contentLine(_, let stored, let line) = row.destination else { return XCTFail("not a content row") }
        XCTAssertEqual(stored, 1)
        let after = before + "\nerror three\nerror four"
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: row.title, identity: line, firstWord: "error", in: after), 3)
    }

    func testEqualLinesAreToldApartByHowManyTwinsFollow() throws {
        let text = "error one\nnoise error\nerror one"
        let rows = JumpPalette.contentRows(for: JumpPaletteQuery(parsing: "!error one"),
                                           sources: [source(tab("Shell"), text)])
        XCTAssertEqual(rows.map(\.title), ["error one", "error one"])
        let lines = rows.compactMap { row -> JumpPaletteLineIdentity? in
            if case .contentLine(_, _, let line) = row.destination { line } else { nil }
        }
        XCTAssertEqual(lines, [identity(0, of: 2), identity(1, of: 2)])
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: lines[0],
                                                     firstWord: "error", in: text), 0)
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: lines[1],
                                                     firstWord: "error", in: text), 2, "Skips the newer twin")
        XCTAssertNil(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: identity(2, of: 2),
                                                   firstWord: "error", in: text), "Not enough twins")
    }

    func testANewTwinMakesTheOlderLineUnidentifiable() {
        let older = identity(1, of: 2)
        let before = "error one\nnoise error\nerror one"
        let after = before + "\nerror one"
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: older,
                                                     firstWord: "error", in: before), 2)
        XCTAssertNil(JumpPalette.occurrenceFromEnd(ofLineTitled: "error one", identity: older,
                                                   firstWord: "error", in: after),
                     "Counting from the end would now pick the middle line")
        XCTAssertNil(JumpPalette.matchesBefore(lineTitled: "error one", identity: older, firstWord: "error", in: after))
    }

    func testMatchesBeforeCountsForwardAndTellsTwinsApart() {
        let text = "error a\nerror error b\nerror a\nnoise"
        XCTAssertEqual(JumpPalette.matchesBefore(lineTitled: "error a", identity: identity(1, of: 2), firstWord: "error", in: text), 0)
        XCTAssertEqual(JumpPalette.matchesBefore(lineTitled: "error a", identity: identity(0, of: 2), firstWord: "error", in: text), 3)
        XCTAssertEqual(JumpPalette.matchesBefore(lineTitled: "error error b", identity: identity(0, of: 1), firstWord: "ERROR", in: text), 1)
        XCTAssertNil(JumpPalette.matchesBefore(lineTitled: "error a", identity: identity(2, of: 2), firstWord: "error", in: text))
        XCTAssertNil(JumpPalette.matchesBefore(lineTitled: "gone", identity: identity(0, of: 1), firstWord: "error", in: text))
    }

    func testRecountIsNilWhenTheLineIsGoneAndMatchesCappedTitles() {
        XCTAssertNil(JumpPalette.occurrenceFromEnd(ofLineTitled: "gone", identity: identity(0, of: 1), firstWord: "x", in: "a\nb"))
        let long = String(repeating: "x", count: 500)
        let capped = String(long.prefix(240))
        XCTAssertEqual(JumpPalette.occurrenceFromEnd(ofLineTitled: capped, identity: identity(0, of: 1), firstWord: "x", in: "\(long)\nxx"), 2)
    }

    func testGroupsAreRunsOfOneSectionAndJumpsWrap() {
        func row(_ section: JumpPaletteSection, _ n: Int) -> JumpPaletteRow {
            JumpPaletteRow(id: "\(n)", section: section, destination: .workspace(WorkspaceID()), title: "\(n)", subtitle: "")
        }
        let rows = [row(.workspaces, 0), row(.workspaces, 1), row(.terminals, 2), row(.workspaces, 3)]
        XCTAssertEqual(JumpPalette.groups(of: rows).map(\.indices), [0..<2, 2..<3, 3..<4])
        XCTAssertEqual(JumpPalette.groupJumpTarget(from: 3, direction: 1, in: rows), 0)
        XCTAssertEqual(JumpPalette.groupJumpTarget(from: 0, direction: -1, in: rows), 3)
        XCTAssertNil(JumpPalette.groupJumpTarget(from: 0, direction: 1, in: []))
    }

    func testRowIdsDoNotShiftWhenAnEarlierTabCloses() throws {
        let first = tab("First"), second = tab("Second")
        let one = JumpPalette.contentRows(for: JumpPaletteQuery(parsing: "!hit"),
                                          sources: [source(first, "hit"), source(second, "hit")])
        let two = JumpPalette.contentRows(for: JumpPaletteQuery(parsing: "!hit"), sources: [source(second, "hit")])
        XCTAssertEqual(one.count, 2)
        XCTAssertEqual(two.map(\.id), [one[1].id], "The row for the surviving tab keeps its id")
    }
}

private extension JumpPaletteRow {
    var sourceItem: SessionNavigationItem {
        switch destination {
        case .tab(let item), .contentLine(let item, _, _): item
        default: preconditionFailure("Row has no tab destination")
        }
    }
}
