import Foundation
import MyTermCore
import XCTest
@testable import MyTerm

/// What `UpdateRestartTests` and `UpdateRestartOfflineTests` share.
@MainActor
class UpdateRestartTestCase: XCTestCase {
    func harness() async throws -> AgentTestHarness {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "UpdateRestartTests.\(UUID().uuidString)"))
        defaults.set(false, forKey: "updates.automaticChecks")
        let updates = UpdateController(
            currentVersion: "0.23", upgradeRoute: .homebrew(command: "unused"), defaults: defaults,
            fetch: { _ in Data("{\"tag_name\":\"v0.24\",\"html_url\":\"https://example.com/release\"}".utf8) },
            runUpgrade: { _, _ in 0 }, installedVersion: { "0.24" }, configurationDirectory: noProfile()
        )
        await updates.check()
        await updates.install()
        XCTAssertEqual(updates.installation, .installed)
        return try AgentTestHarness(updates: updates) { directory in
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        }
    }
}

@MainActor
final class UpdateRestartTests: UpdateRestartTestCase {
    func testDeletedRecoveryDirectoryPreventsScheduledRestart() async throws {
        let harness = try await harness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let tab = try XCTUnwrap(workspace.selectedTab)
        let session = try XCTUnwrap(tab.terminalSession)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        model.liveAgentTabs[tab.id] = "claude"
        model.recordAgentSession(
            AgentActivityReport(agent: "claude", activity: .finished, sessionID: "directory-test", workingDirectory: directory),
            workspaceID: workspace.id, tabGroupID: group.id, tabID: tab.id, sessionID: session.id
        )
        XCTAssertNil(model.updateRestartRecoveryWarning)
        try FileManager.default.removeItem(at: directory)
        XCTAssertNotNil(model.updateRestartRecoveryWarning)
        model.waitToRestartAfterUpdate(restart: { XCTFail("Deleted directory cannot recover") })
        XCTAssertFalse(model.waitsToRestartAfterUpdate)
    }

    func testRecoveryUsesTheSavedPaneDirectoryWhenTheHookHasNone() async throws {
        let harness = try await harness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let tab = try XCTUnwrap(workspace.selectedTab)
        let session = try XCTUnwrap(tab.terminalSession)
        try model.store.updateTerminalWorkingDirectory(workspaceID: workspace.id, tabGroupID: group.id,
                                                       tabID: tab.id, workingDirectory: FileManager.default.temporaryDirectory)
        model.liveAgentTabs[tab.id] = "claude"
        model.recordAgentSession(
            AgentActivityReport(agent: "claude", activity: .finished, sessionID: "pane-directory-test"),
            workspaceID: workspace.id, tabGroupID: group.id, tabID: tab.id, sessionID: session.id
        )
        XCTAssertNil(model.updateRestartRecoveryWarning)
    }

    func testMissingRecoveryMetadataPreventsScheduling() async throws {
        let harness = try await harness()
        let model = harness.model
        let tabID = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first?.selectedTabID)
        model.liveAgentTabs[tabID] = "claude"
        XCTAssertNotNil(model.updateRestartRecoveryWarning)
        model.waitToRestartAfterUpdate(restart: { XCTFail("Cannot resume this agent") })
        XCTAssertFalse(model.waitsToRestartAfterUpdate)
    }
}

@MainActor
final class RestartInventoryTests: XCTestCase {
    private func harness() throws -> AgentTestHarness {
        try AgentTestHarness { directory in
            addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        }
    }

    func testAnAgentInFrontWithNoSavedSessionIsExpectedAndWarnedAbout() throws {
        let model = try harness().model
        let tab = try XCTUnwrap(model.selectedWorkspace.selectedTab)
        model.foregroundAgentTabs[tab.id] = .codex

        let agents = model.restartInventory().agents
        XCTAssertEqual(agents.map(\.agent), [.codex])
        XCTAssertEqual(agents.first?.problem, .noSavedSession)
    }

    func testAPlainShellIsNotAnAgent() throws {
        XCTAssertEqual(try harness().model.restartInventory(), RestartInventory())
    }

    func testEvidenceNeedsAHookReportSinceTheRestartFromAnAgentStillThere() throws {
        let model = try harness().model
        let tab = try XCTUnwrap(model.selectedWorkspace.selectedTab)
        let since = Date()
        model.agentHookReportDates[tab.id] = since.addingTimeInterval(1)
        XCTAssertTrue(model.restartEvidence(since: since).isEmpty)
        model.liveAgentTabs[tab.id] = "claude"
        XCTAssertEqual(model.restartEvidence(since: since), [tab.id])
        XCTAssertTrue(model.restartEvidence(since: since.addingTimeInterval(2)).isEmpty)
    }

    func testProblemsAreAnnouncedOnlyWhenTheRestartWindowIsNotOnScreen() throws {
        let harness = try harness()
        let model = harness.model
        model.connectRestartReporting()
        var report = RestartReport(inventory: RestartInventory(agents: [RestartExpectedAgent(
            tab: RestartTabRef(workspaceID: model.selectedWorkspace.id, tabID: TabID(rawValue: UUID()),
                               workspaceName: "game", tabName: "prototype", serverSession: nil),
            agent: .codex, problem: .noSavedSession)]), now: Date())
        report.beginRestarting(at: Date())
        report.beginResuming(at: Date())

        model.isRestartWindowVisible = { true }
        model.updates.restartFinishedWithProblems(report)
        XCTAssertTrue(harness.poster.restartResults.isEmpty)

        model.isRestartWindowVisible = { false }
        model.updates.restartFinishedWithProblems(report)
        XCTAssertEqual(harness.poster.restartResults.map(\.title), ["The agent didn’t come back"])
        XCTAssertEqual(harness.poster.restartResults.map(\.body), ["1 needs a look"])
    }
}
