import Foundation
import MyTermCore
import Observation
import XCTest
@testable import MyTerm

@MainActor
final class AgentIdentityLookupOfflineTests: AgentIdentityLookupTestCase {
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
}
