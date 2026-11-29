import Foundation
import MyTermCore
import Observation
import XCTest
@testable import MyTerm

@MainActor
final class AgentIdentityLookupTests: XCTestCase {
    func testBrowserSelectionKeepsLastTerminalInWorkspaceStatus() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("myterm-agent-focus-\(UUID().uuidString)", isDirectory: true)
        let model = try makeModel(directory: directory)
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let terminal = try model.store.addTerminalTab(
            to: workspace.id, tabGroupID: group.id, selectsCreatedTab: false
        )
        let browser = try model.store.addBrowserTab(
            to: workspace.id, tabGroupID: group.id,
            url: XCTUnwrap(URL(string: "https://example.test"))
        )
        model.liveAgentTabs[group.selectedTabID] = "codex"
        model.liveAgentTabs[terminal] = "claude"

        XCTAssertEqual(model.workspaceStatusTerminal(for: workspace.id), group.selectedTabID)
        XCTAssertEqual(model.agentIdentity(forWorkspace: workspace.id), .codex)

        model.selectTab(terminal, in: group.id, focusContent: false)
        model.selectTab(browser, in: group.id, focusContent: false)

        XCTAssertEqual(model.selectedWorkspace.selectedTabID, browser)
        XCTAssertEqual(model.workspaceStatusTerminal(for: workspace.id), terminal)
        XCTAssertEqual(model.agentIdentity(forWorkspace: workspace.id), .claude)

        try model.store.flush()
        let reopened = try makeModel(directory: directory, cleansUp: false)
        XCTAssertEqual(reopened.selectedWorkspace.selectedTabID, browser)
        XCTAssertEqual(reopened.workspaceStatusTerminal(for: workspace.id), terminal)
    }

    func testDraggingBrowserToNewPaneKeepsDepartingTerminalInWorkspaceStatus() throws {
        let model = try makeModel()
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let terminal = try model.store.addTerminalTab(
            to: workspace.id, tabGroupID: group.id, selectsCreatedTab: false
        )
        let browser = try model.store.addBrowserTab(
            to: workspace.id, tabGroupID: group.id,
            url: XCTUnwrap(URL(string: "https://example.test")), selectsCreatedTab: false
        )
        model.selectTab(terminal, in: group.id, focusContent: false)

        let result = model.moveTabToNewGroup(
            sourceTabGroupID: group.id, tabID: browser, beside: group.id, edge: .right
        )

        guard case .moved = result else { return XCTFail("Browser tab did not move") }
        XCTAssertEqual(model.selectedWorkspace.selectedTabID, browser)
        XCTAssertEqual(model.workspaceStatusTerminal(for: workspace.id), terminal)
    }

    func testSavedSessionHasNoIdentityUntilLiveReportAndLosesItOnExit() throws {
        for identity in AgentIdentity.allCases {
            let model = try makeModel()
            let workspace = model.selectedWorkspace
            let group = try XCTUnwrap(workspace.focusedTabGroup)
            let tabID = group.selectedTabID
            let saved = AgentSessionHandle(agent: identity.rawValue, sessionID: "saved-session")
            try model.store.updateTerminalAgentSession(
                workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID, agentSession: saved
            )

            XCTAssertNil(model.agentIdentity(forTab: tabID))
            XCTAssertNil(model.agentIdentity(forWorkspace: workspace.id))

            model.recordAgentPresence(
                AgentActivityReport(agent: identity.rawValue, activity: .ready),
                workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID
            )
            XCTAssertEqual(model.agentIdentity(forTab: tabID), identity)
            XCTAssertEqual(model.agentIdentity(forWorkspace: workspace.id), identity)

            model.recordAgentPresence(
                AgentActivityReport(agent: identity.rawValue, activity: .exited),
                workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID
            )
            XCTAssertNil(model.agentIdentity(forTab: tabID))
            XCTAssertNil(model.agentIdentity(forWorkspace: workspace.id))
            XCTAssertEqual(
                model.tab(workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID)?
                    .terminalSession?.agentSession,
                saved
            )
        }
    }

    func testWorkspaceIdentityFollowsFocusedPaneAndClearedPresence() throws {
        let model = try makeModel()
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        model.recordAgentPresence(
            AgentActivityReport(agent: "claude", activity: .ready),
            workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID
        )
        let split = try model.store.splitTabGroup(workspaceID: workspace.id, tabGroupID: group.id, edge: .right)
        XCTAssertNil(model.agentIdentity(forWorkspace: workspace.id))
        model.recordAgentPresence(
            AgentActivityReport(agent: "codex", activity: .ready),
            workspaceID: workspace.id, tabGroupID: split.tabGroupID, tabID: split.tabID
        )
        XCTAssertEqual(model.agentIdentity(forWorkspace: workspace.id), .codex)
        try model.store.focusTabGroup(workspaceID: workspace.id, tabGroupID: group.id)
        XCTAssertEqual(model.agentIdentity(forWorkspace: workspace.id), .claude)
        model.forgetAgentPresence(forTab: group.selectedTabID)
        XCTAssertNil(model.agentIdentity(forTab: group.selectedTabID))
        XCTAssertNil(model.agentIdentity(forWorkspace: workspace.id))
    }

    func testBothLookupsObserveLivePresenceMutationsWithoutStateVersionChange() throws {
        let model = try makeModel()
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let version = model.stateVersion
        for activity in [AgentActivity.ready, .exited] {
            let tabChanged = expectation(description: "Tab identity observes \(activity)")
            let workspaceChanged = expectation(description: "Workspace identity observes \(activity)")
            withObservationTracking {
                _ = model.agentIdentity(forTab: group.selectedTabID)
            } onChange: {
                tabChanged.fulfill()
            }
            withObservationTracking {
                _ = model.agentIdentity(forWorkspace: workspace.id)
            } onChange: {
                workspaceChanged.fulfill()
            }
            model.recordAgentPresence(
                AgentActivityReport(agent: "claude", activity: activity),
                workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID
            )
            wait(for: [tabChanged, workspaceChanged], timeout: 1)
            XCTAssertEqual(model.stateVersion, version)
        }
    }

    private func makeModel(directory: URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("myterm-agent-identity-\(UUID().uuidString)", isDirectory: true),
                           cleansUp: Bool = true) throws -> AppModel {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if cleansUp {
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        }
        return try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false
        )
    }
}
