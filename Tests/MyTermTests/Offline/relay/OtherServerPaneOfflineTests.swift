import MyTermCore
import MyTermPlatform
@testable import MyTermRemote
import XCTest
@testable import MyTerm

@MainActor
final class OtherServerPaneOfflineTests: OtherServerPaneTestCase {
    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    func testNewTabsAndSplitsFollowTheServerOfThePaneInFront() async throws {
        let model = try makeModel()
        model.createTerminalTab(on: .server("linux"))
        try await wait { selected(model)?.serverID == "linux" }
        XCTAssertNotNil(selected(model)?.serverSessionID)

        let count = model.store.selectedWorkspace.allTabs.count
        model.createTerminalTab()
        try await wait { model.store.selectedWorkspace.allTabs.count == count + 1 }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.splitFocusedTerminal(orientation: .horizontal)
        try await wait { model.store.selectedWorkspace.orderedGroups.count == 2 }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.createBrowserTab()
        try await wait { selected(model)?.browserSession != nil }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.createTerminalTab(on: .server(nil))
        XCTAssertNil(selected(model)?.serverID)
        XCTAssertNil(model.errorDescription)
    }

    func testAWorkspaceOnAnotherServerStartsNoShellHere() async throws {
        let model = try makeModel()
        let before = model.store.workspaces.count

        model.createWorkspace(on: .server("linux"))
        try await wait { model.store.workspaces.count == before + 1 }

        XCTAssertEqual(model.store.selectedWorkspace.allTabs.map(\.serverID), ["linux"])
        XCTAssertNil(model.errorDescription)
    }

    func testMovingKeepsTheServerAndClosingStopsItsShell() async throws {
        let model = try makeModel()
        model.createTerminalTab(on: .server("linux"))
        try await wait { selected(model)?.serverID == "linux" }
        let tab = try XCTUnwrap(selected(model))
        let group = model.store.selectedWorkspace.focusedTabGroupID

        let moved = model.moveTabToNewGroup(sourceTabGroupID: group, tabID: tab.id, beside: group, edge: .right)
        guard case .moved(let destination) = moved else { return XCTFail("\(moved)") }
        XCTAssertEqual(selected(model)?.serverSessionID, tab.serverSessionID)

        XCTAssertEqual(model.store.selectedWorkspace.focusedTabGroupID, destination)
        model.closeTab(tab.id)
        try await wait { recorder.calls.contains("stop") }
    }
}
