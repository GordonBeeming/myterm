import Foundation
import XCTest
@testable import MyTermCore

final class TabServerTests: XCTestCase {
    func testATabKeepsItsServerThroughSavingAndRepair() throws {
        let remote = Tab(content: .terminal(TerminalSession()), serverID: "linux", serverSessionID: "session")
        let twin = Tab(id: remote.id, content: .terminal(TerminalSession()), serverID: "linux")
        let workspace = Workspace(title: "Workspace", tabs: [remote, twin])
        let snapshot = WorkspaceStoreSnapshot(workspaces: [workspace], selectedWorkspaceID: workspace.id)

        let data = try JSONEncoder().encode(snapshot)
        let tabs = try JSONDecoder().decode(WorkspaceStoreSnapshot.self, from: data).workspaces[0].allTabs

        XCTAssertEqual(tabs.map(\.serverID), ["linux", "linux"])
        XCTAssertEqual(tabs[0].serverSessionID, "session")
        XCTAssertEqual(try WorkspaceStore.unrecognizedKeys(in: data), [])
    }

    func testAThisMacTabIsSavedWithoutAServer() throws {
        let data = try JSONEncoder().encode(Tab.terminal())
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("serverID"))
        XCTAssertFalse(text.contains("serverSessionID"))
    }
}
