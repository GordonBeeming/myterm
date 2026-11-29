import Foundation
import XCTest
@testable import MyTermCore

final class TerminalActivityTests: XCTestCase {
    private func workspace(_ title: String, tabs: Int, selected: Int = 0) -> Workspace {
        let made = (0..<tabs).map { _ in Tab.terminal() }
        return Workspace(title: title, tabs: made, selectedTabID: made[selected].id)
    }

    private func sessionIDs(_ entries: [TerminalActivity.Entry]) -> [TerminalSessionID] {
        entries.map(\.session.id)
    }

    func testTheSelectedWorkspaceStartsFirstWithItsFrontTabAhead() throws {
        let old = workspace("Old", tabs: 1)
        let current = workspace("Current", tabs: 3, selected: 2)
        var activity = TerminalActivity()
        activity.record(try XCTUnwrap(old.allTabs[0].terminalSession?.id), at: Date(timeIntervalSince1970: 500))

        let order = sessionIDs(activity.restoreOrder(of: [old, current], selectedWorkspaceID: current.id))

        let currentIDs = current.allTabs.compactMap(\.terminalSession?.id)
        XCTAssertEqual(order, [currentIDs[2], currentIDs[0], currentIDs[1], old.allTabs[0].terminalSession!.id])
    }

    func testOtherTerminalsStartMostRecentFirstThenUnstampedFromTheBottomOfTheSidebar() throws {
        let selected = workspace("Selected", tabs: 1)
        let top = workspace("Top", tabs: 2)
        let middle = workspace("Middle", tabs: 1)
        let bottom = workspace("Bottom", tabs: 2)
        let topIDs = top.allTabs.compactMap(\.terminalSession?.id)
        let middleID = try XCTUnwrap(middle.allTabs[0].terminalSession?.id)
        let bottomIDs = bottom.allTabs.compactMap(\.terminalSession?.id)
        var activity = TerminalActivity()
        activity.record(topIDs[1], at: Date(timeIntervalSince1970: 2_000))
        activity.record(middleID, at: Date(timeIntervalSince1970: 1_000))

        let order = sessionIDs(activity.restoreOrder(of: [selected, top, middle, bottom], selectedWorkspaceID: selected.id))

        XCTAssertEqual(order, [
            selected.allTabs[0].terminalSession!.id,
            topIDs[1], middleID,
            bottomIDs[0], bottomIDs[1], topIDs[0],
        ])
    }

    func testBrowserTabsAreNotRestoredAsTerminals() {
        let terminal = Tab.terminal()
        let browser = Tab.browser(url: URL(string: "https://example.com")!)
        let mixed = Workspace(title: "Mixed", tabs: [browser, terminal], selectedTabID: browser.id)

        let order = TerminalActivity().restoreOrder(of: [mixed], selectedWorkspaceID: mixed.id)

        XCTAssertEqual(order.map(\.tabID), [terminal.id])
    }

    func testRepeatedActivityInsideTheIntervalDoesNotMoveTheStamp() {
        let id = TerminalSessionID()
        var activity = TerminalActivity()
        let start = Date(timeIntervalSince1970: 10_000)

        XCTAssertTrue(activity.record(id, at: start))
        XCTAssertFalse(activity.record(id, at: start.addingTimeInterval(TerminalActivity.recordingInterval - 1)))
        XCTAssertEqual(activity.lastActive[id], start)
        XCTAssertTrue(activity.record(id, at: start.addingTimeInterval(TerminalActivity.recordingInterval)))
    }

    func testStampsSurviveEncodingAndClosedTerminalsAreDropped() throws {
        let kept = TerminalSessionID(), closed = TerminalSessionID()
        var activity = TerminalActivity()
        activity.record(kept, at: Date(timeIntervalSince1970: 1_234.5))
        activity.record(closed, at: Date(timeIntervalSince1970: 99))

        var decoded = try JSONDecoder().decode(TerminalActivity.self, from: JSONEncoder().encode(activity))
        XCTAssertEqual(decoded, activity)
        decoded.retain(only: [kept])

        XCTAssertEqual(decoded.lastActive, [kept: Date(timeIntervalSince1970: 1_234.5)])
    }
}
