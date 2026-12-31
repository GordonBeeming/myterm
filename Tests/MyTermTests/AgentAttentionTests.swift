import Foundation
import XCTest
import MyTermCore
@testable import MyTerm

@MainActor
final class AgentAttentionTests: XCTestCase {
    func testATabTheUserCannotSeeIsMarkedUntilTheyReachIt() throws {
        let harness = try makeHarness()
        let model = harness.model
        let firstWorkspace = model.selectedWorkspace
        let group = try XCTUnwrap(firstWorkspace.orderedGroups.first)
        let tabID = group.selectedTabID

        model.createWorkspace()
        XCTAssertNotEqual(model.selectedWorkspace.id, firstWorkspace.id)

        harness.record(.finished, workspaceID: firstWorkspace.id, tabGroupID: group.id, tabID: tabID)
        XCTAssertEqual(model.agentAttention(forTab: tabID), .finished)
        XCTAssertEqual(model.agentAttention(forWorkspace: firstWorkspace.id), .finished)
        XCTAssertNil(model.agentAttention(forWorkspace: model.selectedWorkspace.id))

        model.selectWorkspace(firstWorkspace.id)
        XCTAssertNil(
            model.agentAttention(forTab: tabID),
            "Reaching the tab retires the cook"
        )
    }

    func testTheTabInFrontOfTheUserIsReadAsItArrives() throws {
        let harness = try makeHarness()
        let workspace = harness.model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        XCTAssertNil(harness.model.agentAttention(forTab: group.selectedTabID))
    }

    func testTheSelectedTabIsStillMarkedWhileTheAppIsBehindAnother() throws {
        let harness = try makeHarness()
        harness.isApplicationActive = false
        let workspace = harness.model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: group.selectedTabID)
        XCTAssertEqual(harness.model.agentAttention(forTab: group.selectedTabID), .finished)

        harness.isApplicationActive = true
        harness.model.markVisibleTabsAsRead()
        XCTAssertNil(harness.model.agentAttention(forTab: group.selectedTabID))
    }

    func testAQuestionSurvivesBeingReadUntilTheAgentMovesOn() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let tabID = group.selectedTabID
        model.createWorkspace()

        harness.record(.awaitingInput, workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID)
        XCTAssertEqual(model.agentAttention(forTab: tabID), .awaitingInput)

        model.selectWorkspace(workspace.id)
        XCTAssertEqual(
            model.agentAttention(forTab: tabID),
            .awaitingInput,
            "Looking at a question is not answering it"
        )

        harness.record(.working, workspaceID: workspace.id, tabGroupID: group.id, tabID: tabID)
        XCTAssertEqual(model.agentAttention(forTab: tabID), .working)
    }

    func testAWorkspaceRowShowsItsMostUrgentTab() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let firstTabID = group.selectedTabID
        model.createTerminalTab()
        let secondTabID = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first?.selectedTabID)
        model.createWorkspace()

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: firstTabID)
        harness.record(.awaitingInput, workspaceID: workspace.id, tabGroupID: group.id, tabID: secondTabID)
        XCTAssertEqual(model.agentAttention(forWorkspace: workspace.id), .awaitingInput)
    }

    func testFocusingASplitPaneMarksItsFinishedTabRead() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspaceID = model.store.selectedWorkspaceID
        let firstGroupID = model.selectedWorkspace.focusedTabGroupID
        let firstTab = try XCTUnwrap(model.selectedTab)
        let firstSessionID = try XCTUnwrap(firstTab.terminalSession?.id)
        model.splitFocusedTerminal(orientation: .horizontal)

        // Arrives while the app is behind another, so the pane being on screen has not read it.
        harness.isApplicationActive = false
        harness.record(.finished, workspaceID: workspaceID, tabGroupID: firstGroupID, tabID: firstTab.id)
        XCTAssertEqual(model.agentAttention(forTab: firstTab.id), .finished)

        model.terminalDidBecomeFirstResponder(
            workspaceID: workspaceID, tabGroupID: firstGroupID, tabID: firstTab.id, sessionID: firstSessionID
        )
        XCTAssertEqual(model.agentAttention(forTab: firstTab.id), .finished, "A background app has not been looked at")

        harness.isApplicationActive = true
        model.splitFocusedTerminal(orientation: .horizontal)
        model.terminalDidBecomeFirstResponder(
            workspaceID: workspaceID, tabGroupID: firstGroupID, tabID: firstTab.id, sessionID: firstSessionID
        )
        XCTAssertNil(model.agentAttention(forTab: firstTab.id))
    }

    func testOpeningAWorkspaceClearsItsRowButHiddenTabsKeepTheirOwnMarker() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let hiddenTabID = group.selectedTabID
        model.createTerminalTab()
        let frontTabID = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first?.selectedTabID)
        model.createWorkspace()

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: hiddenTabID)
        XCTAssertEqual(model.agentAttention(forWorkspace: workspace.id), .finished)

        model.selectWorkspace(workspace.id)
        XCTAssertNil(model.agentAttention(forWorkspace: workspace.id), "The row has shown it")
        XCTAssertEqual(model.agentAttention(forTab: hiddenTabID), .finished, "The tab still waits to be opened")

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: hiddenTabID)
        XCTAssertEqual(model.agentAttention(forTab: hiddenTabID), .finished)
        model.createWorkspace()
        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: hiddenTabID)
        XCTAssertEqual(model.agentAttention(forWorkspace: workspace.id), .finished, "A new report counts again")
        _ = frontTabID
    }

    func testABackgroundWorkspaceSwitchLeavesTheRowLitUntilMyTermIsInFront() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let hiddenTabID = group.selectedTabID
        model.createTerminalTab()
        model.createWorkspace()
        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: hiddenTabID)

        harness.isApplicationActive = false
        model.selectWorkspace(workspace.id)
        XCTAssertEqual(model.agentAttention(forWorkspace: workspace.id), .finished, "nobody has seen the row yet")

        harness.isApplicationActive = true
        model.markVisibleTabsAsRead()
        XCTAssertNil(model.agentAttention(forWorkspace: workspace.id), "coming to MyTerm shows it")
        XCTAssertEqual(model.agentAttention(forTab: hiddenTabID), .finished)
    }

    func testReplayedFinishedStateDoesNotRelightAnOpenedRow() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let hiddenTabID = group.selectedTabID
        model.createTerminalTab()
        model.createWorkspace()

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: hiddenTabID)
        model.selectWorkspace(workspace.id)
        model.createWorkspace()
        XCTAssertNil(model.agentAttention(forWorkspace: workspace.id))

        model.recordAgentActivity(
            AgentActivityReport(agent: "claude", activity: .finished),
            workspaceID: workspace.id,
            tabGroupID: group.id,
            tabID: hiddenTabID,
            isRestoration: true
        )
        XCTAssertEqual(model.agentAttention(forTab: hiddenTabID), .finished)
        XCTAssertNil(model.agentAttention(forWorkspace: workspace.id), "A replay is not news")
    }

    func testClosingAMarkedTabForgetsIt() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let firstTabID = group.selectedTabID
        model.createTerminalTab()

        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: firstTabID)
        XCTAssertEqual(model.agentAttention(forTab: firstTabID), .finished)

        model.closeTab(firstTabID)
        XCTAssertNil(model.agentAttention(forTab: firstTabID))
        XCTAssertNil(model.agentAttention(forWorkspace: workspace.id))
    }

    func testUpdateRestartCountsHiddenWorkingAgentsAndUnansweredQuestions() throws {
        let harness = try makeHarness()
        let model = harness.model
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let first = group.selectedTabID
        model.createTerminalTab()
        let second = try XCTUnwrap(model.selectedWorkspace.orderedGroups.first?.selectedTabID)
        model.createWorkspace()
        harness.record(.working, workspaceID: workspace.id, tabGroupID: group.id, tabID: first)
        harness.record(.awaitingInput, workspaceID: workspace.id, tabGroupID: group.id, tabID: second)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 2)
        model.markAsRead(tabID: second)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 2)
        harness.record(.finished, workspaceID: workspace.id, tabGroupID: group.id, tabID: first)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 1)
        harness.record(.working, workspaceID: workspace.id, tabGroupID: group.id, tabID: first)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 2, "New work must join the wait")
        harness.record(.exited, workspaceID: workspace.id, tabGroupID: group.id, tabID: second)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 1)
        model.selectWorkspace(workspace.id)
        model.closeTab(first)
        XCTAssertEqual(model.updateRestartBlockingAgentCount, 0)
    }

    private func makeHarness() throws -> AgentTestHarness {
        try AgentTestHarness { directory in
            addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        }
    }
}

/// An `AppModel` with the two things agent attention depends on under the test's control: whether
/// MyTerm is the app in front, and where notifications go.
@MainActor
final class AgentTestHarness {
    let model: AppModel
    let poster: RecordingNotificationPoster
    let notifications: AgentNotificationSettings

    var isApplicationActive: Bool {
        get { activeFlag.isActive }
        set { activeFlag.isActive = newValue }
    }

    private let activeFlag: ActiveFlag

    init(updates: UpdateController? = nil, registerTeardown: (URL) -> Void) throws {
        let poster = RecordingNotificationPoster()
        let activeFlag = ActiveFlag()
        self.poster = poster
        self.activeFlag = activeFlag

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-agent-attention-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        registerTeardown(directory)

        let defaults = try XCTUnwrap(UserDefaults(suiteName: "myterm-agent-tests-\(UUID().uuidString)"))
        notifications = AgentNotificationSettings(channel: .development, defaults: defaults)
        model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            updates: updates,
            agentNotifications: notifications,
            makeAgentNotificationPoster: { poster },
            isApplicationActive: { activeFlag.isActive }
        )
    }

    func record(
        _ activity: AgentActivity,
        agent: String = "claude",
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID
    ) {
        model.recordAgentActivity(
            AgentActivityReport(agent: agent, activity: activity),
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        )
    }
}

@MainActor
final class ActiveFlag {
    var isActive = true
}

@MainActor
final class RecordingNotificationPoster: AgentNotificationPosting {
    var openTab: ((WorkspaceID, TabID) -> Void)?
    var openRestartResult: (() -> Void)?
    var openConversation: ((String) -> Void)?
    private(set) var conversationPosts: [ConversationNotification] = []

    func post(_ notification: ConversationNotification) {
        conversationPosts.append(notification)
    }
    private(set) var restartResults: [(title: String, body: String)] = []

    func postRestartResult(title: String, body: String) {
        restartResults.append((title, body))
    }
    private(set) var authorizationRequests = 0
    private(set) var posted: [AgentNotification] = []

    func requestAuthorization() {
        authorizationRequests += 1
    }

    func post(_ notification: AgentNotification) {
        posted.append(notification)
    }
}
