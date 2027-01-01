import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import XCTest

@testable import MyTerm

/// The life of an agent session in a pane, driven through the same path the hooks use: the
/// terminal session's event callback. Every test here is an order of events the hooks can
/// actually produce, or a process event that arrives around them.
@MainActor
final class AgentLifecycleTests: XCTestCase {
    private var directories: [URL] = []

    override func tearDown() async throws {
        for directory in directories {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: - Hook order

    func testStartupCommandWarningShowsItsMessageWithoutEndingTheTerminal() throws {
        let fixture = try makeFixture(isActive: false)
        let message = "Shell startup did not signal readiness."
        fixture.session.emit(.initialCommandFailed(TerminalSessionFailure(message: message)))
        XCTAssertEqual(fixture.model.terminalNotices[try fixture.terminalSessionID()]?.message, message)
        XCTAssertNil(fixture.model.errorDescription, "a pane's warning stays on that pane")
        XCTAssertTrue(fixture.session.isRunning)
    }

    func testASlowShellsWaitingNoticeIsNotAProblemAndClearsWhenTheCommandIsSent() throws {
        let fixture = try makeFixture(isActive: false)
        let sessionID = try fixture.terminalSessionID()
        let workspaceID = try XCTUnwrap(fixture.model.store.workspaces.first?.id)
        fixture.session.emit(.runtimeNotice("Shell startup is taking longer than usual."))
        XCTAssertEqual(fixture.model.terminalNotices[sessionID]?.kind, .notice)
        XCTAssertFalse(fixture.model.hasTerminalNotice(inWorkspace: workspaceID),
                       "a shell that is only slow must not flag its workspace as a problem")
        fixture.session.emit(.initialCommandSentAfterDelay)
        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    // MARK: - Reconnect notices wait out a quick restart

    func testTheReconnectNoticeWaitsFiveSecondsFromTheDropByDefault() throws {
        let fixture = try makeFixture(isActive: false)
        XCTAssertEqual(fixture.model.reconnectNoticeDelay, .seconds(5))
    }

    func testAPaneThatReconnectsWithinTheGraceNeverShowsTheReconnectingNotice() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(120)
        let sessionID = try fixture.terminalSessionID()

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        XCTAssertNil(fixture.model.terminalNotices[sessionID], "nothing is shown the moment the connection drops")
        fixture.session.emit(.transportAttached)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    func testAPaneStillReconnectingAfterTheGraceShowsTheNoticeAndClearsItWhenBack() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(40)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        // A busy machine can hold up the timer for seconds, so this waits for the notice itself.
        let deadline = ContinuousClock.now + .seconds(30)
        while fixture.model.terminalNotices[sessionID] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fixture.model.terminalNotices[sessionID],
                       TerminalPaneNotice(message: "MyTerm server is unavailable.", kind: .reconnecting))

        fixture.session.emit(.transportAttached)
        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    func testAPaneThatIsBackWhenTheTimerFiresShowsNothingEvenIfTheAttachEventWasMissed() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(40)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false
        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.isTransportAttached = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(fixture.model.terminalNotices[sessionID], "the pane's own state is checked, not just the events")
    }

    func testAShellThatEndsWhileTheNoticeIsPendingNeverGetsIt() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(60)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false
        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.emit(.processTerminated(exitCode: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotEqual(fixture.model.terminalNotices[sessionID]?.kind, .reconnecting)
    }

    func testAnAgentBecomingBusyIsRecordedEvenIfItFinishesBeforeTheNextSample() throws {
        let fixture = try makeFixture(isActive: false)
        let before = try XCTUnwrap(fixture.model.legacyRestartBlockerChangedAt, "starting the pane is recorded too")
        fixture.emit(.working, session: "turn-1")
        let recorded = try XCTUnwrap(fixture.model.legacyRestartBlockerChangedAt)
        XCTAssertGreaterThan(recorded, before)
        fixture.emit(.finished, session: "turn-1")
        XCTAssertEqual(fixture.model.legacyRestartBlockerChangedAt, recorded, "finishing is not a new blocker")
        XCTAssertEqual(fixture.model.legacyRestartBlockingCount, 0)
    }

    func testAPaneThatDropsItsConnectionIsRecordedAsABlocker() throws {
        let fixture = try makeFixture(isActive: false)
        let before = fixture.model.legacyRestartBlockerChangedAt
        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        XCTAssertNotNil(fixture.model.legacyRestartBlockerChangedAt)
        XCTAssertNotEqual(fixture.model.legacyRestartBlockerChangedAt, before)
    }

    func testPanesStillConnectingCountAsBusyForTheLegacyWait() throws {
        let fixture = try makeFixture(isActive: false)
        XCTAssertEqual(fixture.model.legacyRestartBlockingCount, 0)
        fixture.session.isStarting = true
        XCTAssertEqual(fixture.model.legacyRestartBlockingCount, 1, "a pane that has not attached has no agent report yet")
        fixture.session.isStarting = false
        fixture.session.isRunning = true
        fixture.session.isTransportAttached = false
        XCTAssertEqual(fixture.model.legacyRestartBlockingCount, 1, "a pane getting back to its shell is not idle")
        fixture.session.isRunning = false
        XCTAssertEqual(fixture.model.legacyRestartBlockingCount, 0, "a pane whose shell ended holds nothing up")
    }

    func testAFailureAfterTheWindowStillShowsTheRecoveryBarAndNothingOverwritesIt() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(120)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.emit(.failed(TerminalSessionFailure(message: "The local Rust server is unavailable.")))
        XCTAssertEqual(fixture.model.terminalNotices[sessionID]?.kind, .error)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(fixture.model.terminalNotices[sessionID],
                       TerminalPaneNotice(message: "The local Rust server is unavailable.", kind: .error),
                       "a late reconnecting notice must not replace the failure")
    }

    // MARK: - Terminal problems stay on their own pane

    func testATerminalFailureIsShownOnItsPaneAndFlagsOnlyItsWorkspace() throws {
        let fixture = try makeFixture(isActive: false)
        let sessionID = try fixture.terminalSessionID()
        let other = try fixture.model.store.createWorkspace(title: "Other", selectsCreatedWorkspace: false)

        fixture.session.emit(.failed(TerminalSessionFailure(message: "The terminal host disconnected.")))

        XCTAssertEqual(fixture.model.terminalNotices[sessionID],
                       TerminalPaneNotice(message: "The terminal host disconnected.", kind: .error))
        XCTAssertNil(fixture.model.errorDescription, "nothing is shown over whichever workspace is open")
        XCTAssertTrue(fixture.model.hasTerminalNotice(inWorkspace: fixture.workspaceID))
        XCTAssertFalse(fixture.model.hasTerminalNotice(inWorkspace: other))

        fixture.model.dismissTerminalNotice(sessionID: sessionID)
        XCTAssertNil(fixture.model.terminalNotices[sessionID])
        XCTAssertFalse(fixture.model.hasTerminalNotice(inWorkspace: fixture.workspaceID))
    }

    func testRuntimeNoticesAndExitStatusesAreShownOnThePane() throws {
        let fixture = try makeFixture(isActive: false)
        let sessionID = try fixture.terminalSessionID()

        fixture.session.emit(.runtimeNotice("Reattached with the most recent history."))
        XCTAssertEqual(fixture.model.terminalNotices[sessionID]?.kind, .notice)
        XCTAssertFalse(fixture.model.hasTerminalNotice(inWorkspace: fixture.workspaceID),
                       "an informational notice does not mark the workspace in the sidebar")

        fixture.session.emit(.processTerminated(exitCode: 0))
        XCTAssertEqual(fixture.model.terminalNotices[sessionID]?.kind, .notice, "a clean exit adds nothing")

        let failing = try makeFixture(isActive: false)
        failing.session.emit(.processTerminated(exitCode: 256))
        XCTAssertEqual(failing.model.terminalNotices[try failing.terminalSessionID()],
                       TerminalPaneNotice(message: "Terminal exited with status 256.", kind: .error))
        XCTAssertNil(failing.model.errorDescription)
    }

    func testClosingAPaneDiscardsItsNotice() throws {
        let fixture = try makeFixture(isActive: false)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.emit(.failed(TerminalSessionFailure(message: "boom")))
        XCTAssertNotNil(fixture.model.terminalNotices[sessionID])

        fixture.model.terminateTerminalSessions()

        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    // MARK: - A shell taken away keeps its conversation

    func testAShellThatWasHungUpKeepsItsConversationForTheNextLaunch() throws {
        // A reboot or a stopped helper hangs up the shell while the agent is still in its
        // conversation. Nothing chose to leave it, so the next launch must resume it.
        for status: Int32? in [SIGHUP, nil] {
            let fixture = try makeFixture(isActive: false)
            fixture.session.activeForegroundProcessName = "claude"
            fixture.emit(.working, session: "abc")

            fixture.session.isRunning = false
            fixture.session.activeForegroundProcessName = nil
            fixture.session.emit(.processTerminated(exitCode: status))

            XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID], "the dead pane holds no live agent")
            XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID))
            XCTAssertEqual(fixture.savedSession?.sessionID, "abc", "status \(String(describing: status)) keeps it")

            // Quitting cleans up idle panes; a stopped shell is not one that finished its agent.
            fixture.model.persistTerminalSnapshots()
            XCTAssertEqual(fixture.savedSession?.sessionID, "abc", "the quit keeps it too")
            fixture.model.persistWorkspaceStore()
            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "claude --resume 'abc'")
        }
    }

    func testAShutdownKeepsEveryConversationWhateverItsHooksReport() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.title("Fix the build")
        XCTAssertEqual(fixture.displayTitle, "Fix the build", "precondition")

        fixture.model.systemWillPowerOff()
        fixture.emit(.exited, session: "abc")
        XCTAssertEqual(fixture.displayTitle, "Fix the build", "the conversation keeps its name")
        fixture.session.emit(.foregroundProcessChanged(nil))
        fixture.session.isRunning = false
        fixture.session.activeForegroundProcessName = nil
        fixture.session.emit(.processTerminated(exitCode: 0))
        fixture.model.persistTerminalSnapshots()

        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")
        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "claude --resume 'abc'")
    }

    func testCompletingAnotherToolDoesNotClearAnOutstandingCodexPermission() throws {
        let fixture = try makeFixture(isActive: false)
        func emit(_ activity: String, tool: String) throws {
            let report = try XCTUnwrap(AgentActivityMarker.report(fromPayload:
                "agent=codex;event=\(activity);session=abc;tool=\(tool)"))
            fixture.session.emit(.agentActivity(report))
        }
        let pending = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        try emit("awaiting_input", tool: pending)
        try emit("working", tool: other)
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput)
        try emit("awaiting_input", tool: pending)
        try emit("working", tool: pending)
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput)
        try emit("working", tool: pending)
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)
    }

    func testCodexToolCompletionClearsThePermissionQuestionDuringTheTurn() throws {
        let fixture = try makeFixture(isActive: false)
        for eventName in ["UserPromptSubmit", "PermissionRequest", "PostToolUse"] {
            let event = try XCTUnwrap(AgentHookTarget.codex.events.first { $0.name == eventName })
            fixture.emit(event.activity, agent: "codex", session: "abc")
            if eventName == "PermissionRequest" {
                XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput)
            }
        }
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)
        XCTAssertFalse(fixture.model.needsAgentAttention(workspaceID: fixture.workspaceID))
    }

    func testAStopBeforeANotificationLeavesTheQuestionStanding() throws {
        let fixture = try makeFixture(isActive: false)

        fixture.emit(.finished, session: "abc")
        fixture.emit(.awaitingInput, session: "abc")

        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput)
        XCTAssertEqual(fixture.model.agentNotificationItems.map(\.activity), [.awaitingInput])
    }

    func testTwoNotificationsWithNoStopBetweenThemKeepOneRow() throws {
        let fixture = try makeFixture(isActive: false)

        fixture.emit(.awaitingInput, session: "abc")
        fixture.emit(.awaitingInput, session: "abc")

        XCTAssertEqual(fixture.model.agentNotificationCount, 1)
        XCTAssertEqual(fixture.model.agentInbox.history.count, 1, "the same question twice is one row")
    }

    func testASessionEndWithNoSessionStartChangesNothing() throws {
        let fixture = try makeFixture(isActive: false)

        fixture.emit(.exited, session: "abc")

        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID))
        XCTAssertTrue(fixture.model.agentAttention.isEmpty)
        XCTAssertTrue(fixture.model.liveAgentTabs.isEmpty)
        XCTAssertNil(fixture.savedSession)
        XCTAssertTrue(fixture.model.agentInbox.history.isEmpty)
    }

    func testAResumeInTheSamePaneMovesTheTabToTheNewConversation() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "first")
        fixture.emit(.working, session: "first")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)

        // The user quits the agent and runs `claude --resume <other>` in the same pane.
        fixture.emit(.exited, session: "first")
        XCTAssertNil(fixture.savedSession)
        fixture.emit(.ready, session: "second")

        XCTAssertEqual(fixture.savedSession?.sessionID, "second")
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "a resumed pane is not working")
    }

    func testASecondSessionStartWithoutAnEndStillFollowsTheNewIdentifier() throws {
        // A SessionEnd can be lost (the hook timed out, or the agent was killed). The next
        // SessionStart in the pane is still the truth about what is running there.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "first")

        fixture.emit(.ready, session: "second")

        XCTAssertEqual(fixture.savedSession?.sessionID, "second")
    }

    func testALateSessionEndFromTheConversationBeforeLeavesTheCurrentOneAlone() throws {
        // The user quits conversation A and starts B in the same pane, but A's SessionEnd hook is
        // slow and lands after B's SessionStart. It is about a conversation the pane has left.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.ready, session: "b")
        fixture.emit(.working, session: "b")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)

        fixture.emit(.exited, session: "a")

        XCTAssertEqual(fixture.savedSession?.sessionID, "b", "the handle is B's")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude", "B is still live")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working, "and still working")
    }

    func testALateSessionStartFromTheConversationBeforeLeavesTheCurrentOneAlone() throws {
        // A's SessionStart hook was slow enough to land after B, which replaced A, had started.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.ready, session: "b")

        fixture.emit(.ready, session: "a")
        fixture.emit(.working, session: "a")

        XCTAssertEqual(fixture.savedSession?.sessionID, "b", "the handle is B's")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "B has not started working")
    }

    func testAThirdConversationInThePaneBecomesTheCurrentOne() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.ready, session: "b")

        fixture.emit(.ready, session: "c")

        XCTAssertEqual(fixture.savedSession?.sessionID, "c")
    }

    func testRejoiningAConversationThePaneLeftIsNotAStaleReport() throws {
        // The user quits A, then runs `claude --resume <a>` in the same pane. Its SessionStart
        // carries an id the pane has retired, and it is the one report that may bring it back.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.exited, session: "a")
        XCTAssertNil(fixture.savedSession)

        fixture.emit(.ready, session: "a")
        fixture.emit(.working, session: "a")

        XCTAssertEqual(fixture.savedSession?.sessionID, "a")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)
    }

    func testASessionEndStillInFlightFromTheEarlierLifeCannotEndTheRejoinedOne() throws {
        // The user quits A and resumes it straight away. A's first SessionEnd hook is slow, and its
        // report lands after the rejoin's SessionStart. Nothing in the report says which life it is
        // from, so until the new life's first turn reports, an end for A is taken for the old one.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.exited, session: "a")
        fixture.emit(.ready, session: "a")
        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "rejoined")

        fixture.emit(.exited, session: "a")
        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "the stale end is dropped")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")

        fixture.emit(.working, session: "a")
        XCTAssertEqual(fixture.savedSession?.sessionID, "a")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)

        // Once the new life has spoken, its own end is heard.
        fixture.emit(.exited, session: "a")
        XCTAssertNil(fixture.savedSession)
        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID])
    }

    func testAStaleSessionEndWithNoIdentifierCannotEndAPendingRejoin() throws {
        // The same slow SessionEnd, but its payload had no usable session id. It still lands
        // between the rejoin's SessionStart and the new life's first turn.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.exited, session: "a")
        fixture.emit(.ready, session: "a")
        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "rejoined")

        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .exited)))

        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "an end that names no conversation is the old one's")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")

        fixture.emit(.working, session: "a")
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .exited)))
        XCTAssertNil(fixture.savedSession, "once the new life has spoken, an unnamed end is its own")
    }

    func testAnotherAgentCannotSpeakForAPendingRejoin() throws {
        // A Claude conversation was rejoined and is waiting for its first turn. A report under
        // another agent's name that happens to carry the same id is not that turn.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.exited, session: "a")
        fixture.emit(.ready, session: "a")
        XCTAssertEqual(fixture.savedSession, AgentSessionHandle(agent: "claude", sessionID: "a"))

        fixture.emit(.working, agent: "codex", session: "a")

        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "no cook")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude", "the pane still holds Claude")
        XCTAssertEqual(fixture.savedSession, AgentSessionHandle(agent: "claude", sessionID: "a"))
    }

    func testAPromptWithNoSessionStartStillAdoptsTheConversation() throws {
        // Hooks installed while an agent was already running: the first thing MyTerm hears is
        // UserPromptSubmit.
        let fixture = try makeFixture(isActive: false)

        fixture.emit(.working, session: "abc")

        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)
    }

    func testALateSessionEndFromTheLastConversationLeavesTheNewOnesName() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "first")
        fixture.title("✳ First topic")
        fixture.emit(.exited, session: "first")
        fixture.emit(.ready, session: "second")
        fixture.title("✳ Second topic")
        XCTAssertEqual(fixture.displayTitle, "Second topic")

        // The first conversation's SessionEnd hook was slow, and lands after the second started.
        fixture.emit(.exited, session: "first")

        XCTAssertEqual(fixture.displayTitle, "Second topic", "a conversation the pane left cannot take the new name")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude", "or the agent")
        XCTAssertEqual(fixture.savedSession?.sessionID, "second", "or the conversation")
    }

    func testAHookThatArrivesAfterTheTabMovedLandsOnThePaneTheTabIsInNow() throws {
        let fixture = try makeFixture(isActive: true)
        fixture.model.createTerminalTab()
        guard case .moved(let newGroupID) = fixture.model.moveTabToNewGroup(
            workspaceID: fixture.workspaceID,
            sourceTabGroupID: fixture.tabGroupID,
            tabID: fixture.tabID,
            beside: fixture.tabGroupID,
            edge: .right
        ) else {
            return XCTFail("precondition: the tab moves into a new pane")
        }
        XCTAssertEqual(fixture.model.selectedWorkspace.group(id: newGroupID)?.selectedTabID, fixture.tabID)

        // The moved tab is selected in its new pane and the app is in front, so a finish there
        // has already been seen. A callback still bound to the old pane would file it unread.
        fixture.emit(.finished, session: "abc")

        XCTAssertTrue(fixture.model.agentNotificationItems.isEmpty)
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID))
    }

    // MARK: - Hooks around the tab's own lifecycle

    func testAHookThatArrivesAfterTheTabClosedTouchesNothing() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.createTerminalTab()
        fixture.model.closeTab(fixture.tabID)
        XCTAssertNil(fixture.model.tab(workspaceID: fixture.workspaceID, tabGroupID: fixture.tabGroupID, tabID: fixture.tabID))

        // The process was told to stop, but bytes it already wrote can still be parsed.
        fixture.emit(.awaitingInput, session: "abc")

        XCTAssertTrue(fixture.model.agentAttention.isEmpty, "a closed tab cannot hold a cook")
        XCTAssertTrue(fixture.model.liveAgentTabs.isEmpty, "a closed tab cannot hold an agent")
        XCTAssertTrue(fixture.model.agentInbox.history.isEmpty, "nothing about a tab that is gone is filed or saved")
    }

    func testAHookThatArrivesAfterTheWorkspaceWasDeletedTouchesNothing() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.createWorkspace()
        fixture.model.deleteWorkspace(fixture.workspaceID)
        XCTAssertFalse(fixture.model.workspaces.contains { $0.id == fixture.workspaceID })

        fixture.emit(.awaitingInput, session: "abc")

        XCTAssertTrue(fixture.model.agentAttention.isEmpty)
        XCTAssertTrue(fixture.model.liveAgentTabs.isEmpty)
        XCTAssertTrue(fixture.model.agentInbox.history.isEmpty)
    }

    func testASessionEndThatArrivesAsTheAppQuitsCannotForgetTheConversation() throws {
        // Quitting sends the agent SIGHUP, and its SessionEnd hook can still write to the PTY
        // before it goes. That hook must not undo the snapshot the quit just wrote, or the
        // conversation the doc promises will survive a restart comes back as a bare prompt.
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")

        fixture.model.persistTerminalSnapshots()
        fixture.model.terminateTerminalSessions()
        fixture.emit(.exited, session: "abc")

        XCTAssertEqual(fixture.savedSession?.sessionID, "abc", "the quit already decided what to keep")

        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "claude --resume 'abc'")
    }

    func testTheShellExitingTakesTheAgentAndItsConversationWithIt() throws {
        // The agent was killed without its SessionEnd hook running, then the shell exited too.
        // The foreground poll stops with the shell, so nothing else can notice the agent is gone,
        // and a pane whose terminal has ended has no conversation to come back to.
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.awaitingInput, session: "abc")
        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")
        XCTAssertEqual(fixture.model.agentNotificationCount, 1)

        fixture.session.emit(.processTerminated(exitCode: 0))

        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "the cook goes")
        XCTAssertEqual(fixture.model.agentNotificationCount, 0, "a dead pane cannot be waiting for anyone")
        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID], "so does the agent")
        XCTAssertNil(fixture.savedSession, "and the conversation")

        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertNil(relaunched.engine.configurations.first?.initialCommand, "the pane comes back to a prompt")
    }

    func testAReportQueuedBehindTheShellsExitTouchesNothing() throws {
        // Markers are forwarded asynchronously, so one the agent wrote before it died can be
        // delivered after the shell's own exit has been handled.
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.session.emit(.processTerminated(exitCode: 0))
        XCTAssertNil(fixture.savedSession, "precondition")

        fixture.emit(.working, session: "abc")

        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "no cook for a dead pane")
        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID], "no agent in it")
        XCTAssertNil(fixture.savedSession, "and nothing to resume into a shell that has ended")
    }

    // MARK: - An agent killed without its SessionEnd

    func testAKilledAgentsPaneDoesNotTakeTheShellsTitle() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        fixture.title("✳ Fix the build")
        XCTAssertEqual(fixture.displayTitle, "Fix the build")

        // kill -9: no SessionEnd. The shell has the pane back and writes its own title.
        fixture.session.activeForegroundProcessName = nil
        fixture.title("myterm — zsh")

        XCTAssertEqual(fixture.displayTitle, "Fix the build", "a shell title is never a conversation name")
    }

    func testTheShellComingBackInFrontRetiresTheAgentTheHooksNeverSaidLeft() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.title("✳ Fix the build")
        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")

        // kill -9: no SessionEnd. The shell has the pane back.
        fixture.session.activeForegroundProcessName = nil
        fixture.session.emit(.foregroundProcessChanged(nil))

        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "the cook goes")
        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID], "so does the agent")
        XCTAssertNil(fixture.savedSession, "and the conversation, as leaving the agent would")
        XCTAssertEqual(fixture.displayTitle, "Terminal", "and the tab is back to its plain label")
    }

    func testAnAgentWhoseShellWasReplacedKeepsItsConversation() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.shellProcessID = 100
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")

        // The server restarted: the pane is on a new shell, which is at its prompt.
        fixture.session.shellProcessID = 200
        fixture.session.activeForegroundProcessName = nil
        fixture.session.emit(.foregroundProcessChanged(nil))

        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID])
        XCTAssertEqual(fixture.savedSession?.sessionID, "abc", "the server may still be resuming it")
        XCTAssertNotNil(fixture.session.restoreCommands.last?.command, "so its command is not withdrawn")
    }

    func testTheShellInFrontOfAPaneWithNoAgentChangesNothing() throws {
        // A relaunch types the resume command into the shell, and the shell is in front until
        // the agent starts. Nothing has reported yet, so there is nothing to retire.
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertEqual(relaunched.savedSession?.sessionID, "abc")

        relaunched.session.emit(.foregroundProcessChanged(nil))

        XCTAssertEqual(relaunched.savedSession?.sessionID, "abc")
    }

    // MARK: - Session identity

    func testResumedCodexShowsItsIdentityBeforeItsFirstHook() throws {
        for launcher in [CodexLauncher.standard, .statusline] {
            let fixture = try makeFixture(isActive: false)
            fixture.session.activeForegroundProcessName = launcher.rawValue
            fixture.session.emit(.agentActivity(AgentActivityReport(
                agent: "codex", activity: .ready, sessionID: "abc", codexLauncher: launcher
            )))
            fixture.model.persistTerminalSnapshots()
            fixture.model.persistWorkspaceStore()

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertNil(relaunched.model.agentIdentity(forTab: fixture.tabID))
            relaunched.session.activeForegroundProcessName = launcher.rawValue
            relaunched.session.emit(.foregroundProcessChanged(launcher.rawValue))

            XCTAssertEqual(relaunched.model.agentIdentity(forTab: fixture.tabID), .codex)
            XCTAssertEqual(relaunched.model.agentIdentity(forWorkspace: fixture.workspaceID), .codex)
            XCTAssertNil(relaunched.model.agentAttention(forTab: fixture.tabID))

            relaunched.session.activeForegroundProcessName = nil
            relaunched.session.emit(.foregroundProcessChanged(nil))
            XCTAssertNil(relaunched.model.agentIdentity(forTab: fixture.tabID))
            XCTAssertEqual(relaunched.savedSession?.sessionID, "abc", "A failed resume must not retire the conversation before a hook confirms it")
        }
    }

    func testUndispatchedRecoveryKeepsItsReferenceWithoutAutomaticallyTryingAgain() throws {
        for agent in ["codex", "grok"] {
            let fixture = try makeFixture(isActive: false)
            let directory = fixture.directory.appending(path: "agent's 👩‍💻 project", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            fixture.session.emit(.agentActivity(AgentActivityReport(
                agent: agent, activity: .ready, sessionID: "original-id", workingDirectory: directory,
                codexLauncher: agent == "codex" ? .statusline : nil
            )))
            let original = try XCTUnwrap(fixture.savedSession)
            fixture.model.persistWorkspaceStore()
            let resume = agent == "codex" ? "codex-statusline resume 'original-id'" : "grok --resume 'original-id'"
            let manualCommand = "cd '\(fixture.directory.path)/agent'\\''s 👩‍💻 project' && \(resume)"

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertNotNil(relaunched.engine.configurations.first?.initialCommand)
            relaunched.session.emit(.initialCommandFailed(TerminalSessionFailure(
                message: "The shell cannot dispatch this initial command."
            )))
            XCTAssertNil(relaunched.session.restoreCommands.last?.command)
            let failureNotice = relaunched.model.terminalNotices[try relaunched.terminalSessionID()]
            XCTAssertEqual(failureNotice?.message.split(separator: "\n").last, Substring(manualCommand))
            relaunched.session.emit(.idleShellStarted)
            relaunched.session.emit(.processTerminated(exitCode: 0))
            relaunched.model.persistTerminalSnapshots()
            relaunched.model.persistWorkspaceStore()

            let reopened = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertNil(reopened.engine.configurations.first?.initialCommand)
            XCTAssertEqual(reopened.savedSession?.sessionID, original.sessionID)
            XCTAssertEqual(reopened.savedSession?.workingDirectory, original.workingDirectory)
            XCTAssertEqual(reopened.savedSession?.codexLauncher, original.codexLauncher)
            let reopenedNotice = reopened.model.terminalNotices[try reopened.terminalSessionID()]
            XCTAssertEqual(reopenedNotice?.message.split(separator: "\n").last, Substring(manualCommand))
            let hostMessage = "Reattached with the most recent terminal history."
            reopened.session.emit(.runtimeNotice(hostMessage))
            let combinedNotice = reopened.model.terminalNotices[try reopened.terminalSessionID()]
            XCTAssertEqual(combinedNotice?.message.split(separator: "\n").first, Substring(hostMessage))
            XCTAssertEqual(combinedNotice?.message.split(separator: "\n").last, Substring(manualCommand))

            reopened.session.emit(.restoredAgentActivity(AgentActivityReport(
                agent: agent, activity: .ready, sessionID: "original-id"
            )))
            XCTAssertEqual(reopened.savedSession?.resumeDispatchFailed, true)
            XCTAssertNil(reopened.session.restoreCommands.last?.command)
            XCTAssertEqual(reopened.model.terminalNotices[try reopened.terminalSessionID()], combinedNotice)

            reopened.emit(.ready, agent: agent, session: "original-id")
            XCTAssertNil(reopened.savedSession?.resumeDispatchFailed)
            XCTAssertEqual(reopened.model.terminalNotices[try reopened.terminalSessionID()]?.message, hostMessage)
        }
    }

    func testAnInitialResumeFailureFollowsItsTerminalIntoAnotherPane() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        let sessionID = try relaunched.terminalSessionID()
        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "codex resume 'original-id'")
        relaunched.model.createTerminalTab()
        guard case .moved(let newGroupID) = relaunched.model.moveTabToNewGroup(
            workspaceID: relaunched.workspaceID, sourceTabGroupID: relaunched.tabGroupID, tabID: relaunched.tabID,
            beside: relaunched.tabGroupID, edge: .right
        ) else { return XCTFail("precondition: the tab moves into a new pane") }

        relaunched.session.emit(.initialCommandFailed(TerminalSessionFailure(
            message: "The shell cannot dispatch this initial command."
        )))

        let moved = relaunched.model.tab(workspaceID: relaunched.workspaceID, tabGroupID: newGroupID,
                                        tabID: relaunched.tabID)?.terminalSession
        XCTAssertEqual(moved?.agentSession?.sessionID, "original-id")
        XCTAssertEqual(moved?.agentSession?.resumeDispatchFailed, true)
        XCTAssertNil(relaunched.session.restoreCommands.last?.command)
        XCTAssertTrue(relaunched.model.terminalNotices[sessionID]?.message.contains("codex resume 'original-id'") == true)
    }

    func testOnlyTheCurrentFallbackRunCanPutItsConversationIntoManualRecovery() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        let previousRun = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)
        fixture.emit(.ready, agent: "codex", session: "replacement-id")
        let currentRun = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)
        let failure = TerminalSessionFailure(message: "The terminal could not accept the saved resume command.")

        fixture.session.emit(.fallbackResumeDispatchFailed(
            command: "codex resume 'original-id'", rearmID: previousRun, failure: failure
        ))
        fixture.session.emit(.fallbackResumeDispatchFailed(
            command: "codex resume 'replacement-id'", rearmID: previousRun, failure: failure
        ))
        XCTAssertEqual(fixture.savedSession?.sessionID, "replacement-id")
        XCTAssertNil(fixture.savedSession?.resumeDispatchFailed)
        XCTAssertNil(fixture.model.terminalNotices[try fixture.terminalSessionID()])

        fixture.session.emit(.fallbackResumeDispatchFailed(
            command: "codex resume 'replacement-id'", rearmID: currentRun, failure: failure
        ))
        XCTAssertEqual(fixture.savedSession?.sessionID, "replacement-id")
        XCTAssertEqual(fixture.savedSession?.resumeDispatchFailed, true)
        XCTAssertNil(fixture.session.restoreCommands.last?.command)
        XCTAssertTrue(fixture.model.terminalNotices[try fixture.terminalSessionID()]?
            .message.contains("codex resume 'replacement-id'") == true)
    }

    func testTurningOffAgentRestorationHidesTheManualRecoveryNotice() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        relaunched.session.emit(.initialCommandFailed(TerminalSessionFailure(
            message: "The shell cannot dispatch this initial command."
        )))
        relaunched.model.updateGlobalSettings { $0.restoresAgentSessions = false }
        relaunched.model.persistWorkspaceStore()

        let reopened = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertNil(reopened.model.terminalNotices[try reopened.terminalSessionID()])
        XCTAssertNil(reopened.engine.configurations.first?.initialCommand)
        XCTAssertEqual(reopened.savedSession?.sessionID, "original-id")
    }

    func testReattachingToAnIdleShellDoesNotRearmItsOldConversation() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        relaunched.model.persistTerminalSnapshots()

        XCTAssertNil(relaunched.savedSession)
        XCTAssertNil(relaunched.session.restoreCommands.last?.command)
    }

    func testServerCompletionStillRetiresTheSavedConversation() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        relaunched.session.emit(.idleShellStarted)

        XCTAssertNil(relaunched.savedSession)
        XCTAssertNil(relaunched.session.restoreCommands.last?.command)
    }

    func testMatchingSessionEndCanBeTheFirstReportAfterReattaching() throws {
        for agent in ["codex", "grok"] {
            let fixture = try makeFixture(isActive: false)
            fixture.emit(.ready, agent: agent, session: "original-id")
            fixture.model.persistWorkspaceStore()

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            relaunched.emit(.exited, agent: agent, session: "original-id")

            XCTAssertNil(relaunched.savedSession)
            XCTAssertNil(relaunched.session.restoreCommands.last?.command)
        }
    }

    func testStartingAnotherConversationSupersedesTheUndispatchedRecovery() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        relaunched.session.emit(.initialCommandFailed(TerminalSessionFailure(
            message: "The shell cannot dispatch this initial command."
        )))
        relaunched.emit(.ready, agent: "codex", session: "new-id")
        relaunched.model.persistWorkspaceStore()

        let reopened = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertEqual(reopened.savedSession?.sessionID, "new-id")
        XCTAssertEqual(reopened.engine.configurations.first?.initialCommand, "codex resume 'new-id'")
    }

    func testForegroundDetectionDoesNotBlockARejoinedSessionsStartHook() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "abc")
        fixture.emit(.exited, agent: "codex", session: "abc")
        fixture.session.activeForegroundProcessName = "codex"
        fixture.session.emit(.foregroundProcessChanged("codex"))

        fixture.emit(.ready, agent: "codex", session: "abc")

        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "codex")
    }

    func testAnUnrelatedForegroundProcessDoesNotBorrowTheSavedAgentsIcon() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "codex"
        fixture.emit(.ready, agent: "codex", session: "abc")
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        relaunched.session.activeForegroundProcessName = "vim"
        relaunched.session.emit(.foregroundProcessChanged("vim"))
        XCTAssertNil(relaunched.model.agentIdentity(forTab: fixture.tabID))
    }

    func testBothAgentsKeepTheConversationAcrossTurnsAndResumeAfterQuit() throws {
        for (agent, command) in [("claude", "claude --resume 'abc'"), ("codex", "codex resume 'abc'")] {
            let fixture = try makeFixture(isActive: false)
            fixture.session.activeForegroundProcessName = agent
            fixture.emit(.ready, agent: agent, session: "abc")
            for _ in 0..<2 {
                fixture.emit(.working, agent: agent, session: "abc")
                fixture.emit(.finished, agent: agent, session: "abc")
            }
            XCTAssertEqual(fixture.savedSession, AgentSessionHandle(agent: agent, sessionID: "abc"))
            fixture.model.persistTerminalSnapshots()
            fixture.model.terminateTerminalSessions()
            fixture.emit(.exited, agent: agent, session: "abc")
            fixture.model.persistWorkspaceStore()

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, command)
            XCTAssertNil(relaunched.model.agentAttention(forTab: fixture.tabID))
            relaunched.session.emit(.foregroundProcessChanged(nil))
            XCTAssertEqual(relaunched.savedSession, AgentSessionHandle(agent: agent, sessionID: "abc"))
        }
    }

    func testClaudeAndCodexPanesResumeTheirOwnConversationsTogether() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "claude-session")
        fixture.model.createTerminalTab()
        let codex = try XCTUnwrap(fixture.engine.sessions.last)
        codex.activeForegroundProcessName = "codex"
        codex.emit(.agentActivity(AgentActivityReport(agent: "codex", activity: .ready, sessionID: "codex-session")))
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertEqual(Set(relaunched.engine.configurations.compactMap(\.initialCommand)), [
            "claude --resume 'claude-session'", "codex resume 'codex-session'",
        ])
    }

    func testUpdatingLaunchDetailsDoesNotRetireTheCurrentConversation() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, agent: "codex", session: "abc")
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "codex", activity: .working,
            sessionID: "abc", workingDirectory: fixture.directory, codexLauncher: .statusline)))
        fixture.emit(.exited, agent: "codex", session: "abc")
        XCTAssertNil(fixture.savedSession)
        XCTAssertNil(fixture.model.liveAgentTabs[fixture.tabID])
    }

    func testBothCodexClientsResumeFromTheConversationDirectoryAfterMultipleLaunches() throws {
        for launcher in [CodexLauncher.standard, .statusline] {
            let fixture = try makeFixture(isActive: false)
            let agentDirectory = fixture.directory.appending(path: "agent worktree", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
            fixture.session.activeForegroundProcessName = launcher.rawValue
            fixture.session.emit(.agentActivity(AgentActivityReport(agent: "codex", activity: .working,
                sessionID: "abc", workingDirectory: agentDirectory, codexLauncher: launcher)))
            // A marker from an older reporter cannot discard known launch details.
            fixture.emit(.finished, agent: "codex", session: "abc")
            XCTAssertEqual(fixture.savedSession?.codexLauncher, launcher)
            XCTAssertEqual(fixture.savedSession?.workingDirectory, agentDirectory.standardizedFileURL)
            fixture.model.persistTerminalSnapshots()
            fixture.model.persistWorkspaceStore()

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "\(launcher.rawValue) resume 'abc'")
            XCTAssertEqual(relaunched.engine.configurations.first?.workingDirectory, agentDirectory.standardizedFileURL)
            relaunched.session.activeForegroundProcessName = launcher.rawValue
            relaunched.model.persistTerminalSnapshots()
            relaunched.model.persistWorkspaceStore()
            let again = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertEqual(again.engine.configurations.first?.initialCommand, "\(launcher.rawValue) resume 'abc'")
        }
    }

    func testAntigravityRecoveryKeepsTheOriginalRouteAcrossRelaunch() throws {
        for (route, expected) in [
            ("remote-agent", "agy --remote-agent --conversation 'agy-conversation'"),
            ("local", "agy --conversation 'agy-conversation'"),
            (nil, "agy --conversation 'agy-conversation'"),
        ] {
            let fixture = try makeFixture(isActive: false)
            let directory = fixture.directory.appending(path: "agent worktree", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let cwd = Data(directory.path.utf8).base64EncodedString()
            let routeField = route.map { ";agy_route=\($0)" } ?? ""
            let report = try XCTUnwrap(AgentActivityMarker.report(fromPayload:
                "agent=antigravity;event=ready;session=agy-conversation;cwd64=\(cwd)\(routeField)"))
            fixture.session.activeForegroundProcessName = "agy"
            fixture.session.emit(.agentActivity(report))
            fixture.emit(.finished, agent: "antigravity", session: "agy-conversation")

            XCTAssertEqual(fixture.session.restoreCommands.last?.command, expected)
            XCTAssertEqual(fixture.session.restoreCommands.last?.directory, directory.standardizedFileURL)
            fixture.model.persistWorkspaceStore()

            let relaunched = try makeFixture(in: fixture.directory, isActive: false)
            XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, expected)
            XCTAssertEqual(relaunched.engine.configurations.first?.workingDirectory, directory.standardizedFileURL)
        }
    }

    func testUnsupportedAntigravityRouteLeavesTheShellAndKeepsTheConversation() throws {
        let fixture = try makeFixture(isActive: false)
        let directory = fixture.directory.appending(path: "original project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cwd = Data(directory.path.utf8).base64EncodedString()
        let report = try XCTUnwrap(AgentActivityMarker.report(fromPayload:
            "agent=antigravity;event=ready;session=original-id;cwd64=\(cwd);agy_route=unknown"))
        fixture.session.emit(.agentActivity(report))
        fixture.emit(.finished, agent: "antigravity", session: "original-id")
        XCTAssertNil(fixture.session.restoreCommands.last?.command)
        XCTAssertEqual(fixture.savedSession?.sessionID, "original-id")
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)
        XCTAssertNil(relaunched.engine.configurations.first?.initialCommand)
        XCTAssertEqual(relaunched.engine.configurations.first?.workingDirectory, directory.standardizedFileURL)
        XCTAssertEqual(relaunched.savedSession?.sessionID, "original-id")
        relaunched.session.emit(.idleShellStarted)
        relaunched.model.persistTerminalSnapshots()
        XCTAssertEqual(relaunched.savedSession?.sessionID, "original-id")
    }

    func testTheServerKeepsTheResumeCommandOfTheConversationInTheFolderItRanIn() throws {
        let fixture = try makeFixture(isActive: false)
        let agentDirectory = fixture.directory.appending(path: "agent worktree", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: agentDirectory, withIntermediateDirectories: true)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .working,
            sessionID: "abc", workingDirectory: agentDirectory)))

        XCTAssertEqual(fixture.session.restoreCommands.last?.command, "claude --resume 'abc'")
        XCTAssertEqual(fixture.session.restoreCommands.last?.directory, agentDirectory.standardizedFileURL)
    }

    func testEveryReportOfOneAgentRunNamesItTheSame() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        let run = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)

        // Turns, setting changes and folder changes all report the same run again.
        fixture.emit(.working, session: "abc")
        fixture.emit(.finished, session: "abc")
        fixture.model.updateGlobalSettings { $0.fontSize += 1 }
        XCTAssertEqual(Set(fixture.session.rearmIDs.compactMap { $0 }), [run])
    }

    func testStartingTheSameConversationAgainIsANewRun() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        fixture.emit(.working, session: "abc")
        fixture.emit(.finished, session: "abc")
        let first = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)

        // The person rejoins before the app heard the first run end: same handle, and a new
        // SessionStart after that run's last turn. (An identical report straight after the first
        // is a repeat, and the filter drops it before it can name a run.)
        fixture.emit(.ready, session: "abc")

        let second = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(fixture.session.restoreCommands.last?.command, "claude --resume 'abc'")
    }

    func testACompactionStartMidTurnDoesNotNameANewRun() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        fixture.emit(.working, session: "abc")
        let run = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)

        // The agent compacts its context in the middle of the turn and reports a SessionStart for
        // the conversation it is already in.
        fixture.emit(.ready, session: "abc")

        XCTAssertEqual(Set(fixture.session.rearmIDs.compactMap { $0 }), [run])
    }

    func testAReportReplayedFromASavedScreenDoesNotNameANewRun() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"

        // After a relaunch the saved screen replays the agent's last report.
        fixture.session.emit(.restoredAgentActivity(AgentActivityReport(
            agent: "claude", activity: .working, sessionID: "abc")))

        XCTAssertEqual(fixture.session.restoreCommands.last?.command, "claude --resume 'abc'")
        let last = try XCTUnwrap(fixture.session.rearmIDs.last)
        XCTAssertNil(last, "no run id, so a finished run on the server is not re-armed")
    }

    func testFillingInTheFolderOfARunDoesNotStartANewRun() throws {
        let fixture = try makeFixture(isActive: false)
        let folder = fixture.directory.appending(path: "agent", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        let run = try XCTUnwrap(fixture.session.rearmIDs.last ?? nil)

        // The same conversation, now reporting where it runs.
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .working,
            sessionID: "abc", workingDirectory: folder)))

        XCTAssertEqual(fixture.savedSession?.workingDirectory, folder.standardizedFileURL)
        XCTAssertEqual(Set(fixture.session.rearmIDs.compactMap { $0 }), [run])
    }

    func testAnEndedRunLeavesNoRunToName() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        fixture.emit(.exited, session: "abc")
        let last = try XCTUnwrap(fixture.session.rearmIDs.last)
        XCTAssertNil(last)
    }

    func testTheServerForgetsTheResumeCommandWhenTheConversationEnds() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        XCTAssertEqual(fixture.session.restoreCommands.last?.command, "claude --resume 'abc'")

        fixture.emit(.exited, session: "abc")

        XCTAssertNil(fixture.session.restoreCommands.last?.command)
    }

    func testTheServerIsNeverToldToResumeWhenRecoveryIsOff() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = false }
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")

        XCTAssertNil(fixture.session.restoreCommands.compactMap(\.command).last)
    }

    func testTheServerIsNeverToldToResumeIntoAFolderThatIsGone() throws {
        let fixture = try makeFixture(isActive: false)
        let gone = fixture.directory.appending(path: "removed", directoryHint: .isDirectory)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .working,
            sessionID: "abc", workingDirectory: gone)))

        XCTAssertNil(fixture.session.restoreCommands.compactMap(\.command).last)
    }

    func testTurningRecoveryOffTellsTheServerToForgetTheCommand() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.ready, session: "abc")
        XCTAssertEqual(fixture.session.restoreCommands.last?.command, "claude --resume 'abc'")

        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = false }

        XCTAssertNil(fixture.session.restoreCommands.last?.command,
                     "a setting that stops restores must also stop the server's copy")
    }

    func testAPaneWithNoConversationStillTellsTheServerWhereItIs() throws {
        let fixture = try makeFixture(isActive: false)
        let folder = fixture.directory.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        fixture.session.emit(.workingDirectoryChanged(folder))

        XCTAssertNil(fixture.session.restoreCommands.last?.command)
        XCTAssertEqual(fixture.session.restoreCommands.last?.directory, folder.standardizedFileURL)
    }

    func testBothAgentsLeaveNothingToResumeAfterAnExplicitExitOrReturnToShell() throws {
        for agent in ["claude", "codex"] {
            for exitsWithHook in [true, false] {
                let fixture = try makeFixture(isActive: false)
                fixture.session.activeForegroundProcessName = agent
                fixture.emit(.ready, agent: agent, session: "abc")
                if exitsWithHook {
                    fixture.emit(.exited, agent: agent, session: "abc")
                } else {
                    fixture.session.activeForegroundProcessName = nil
                    fixture.session.emit(.foregroundProcessChanged(nil))
                }
                XCTAssertNil(fixture.savedSession)
                fixture.model.persistTerminalSnapshots()
                fixture.model.persistWorkspaceStore()

                let relaunched = try makeFixture(in: fixture.directory, isActive: false)
                XCTAssertNil(relaunched.engine.configurations.first?.initialCommand)
            }
        }
    }

    func testCodexEndingCannotDiscardAClaudeConversationInTheSamePane() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.working, session: "abc")

        fixture.emit(.exited, agent: "codex", session: "turn-9")

        XCTAssertEqual(fixture.savedSession?.sessionID, "abc")
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")
    }

    func testTheSameConversationInTwoPanesIsKeptByBoth() throws {
        // `claude --resume <id>` in a second pane. Each pane holds the handle; closing one must
        // not take the conversation off the other.
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "shared")
        fixture.model.createTerminalTab()
        let second = try XCTUnwrap(fixture.engine.sessions.last)
        let secondTabID = try XCTUnwrap(fixture.model.selectedWorkspace.group(id: fixture.tabGroupID)?.selectedTabID)
        XCTAssertNotEqual(secondTabID, fixture.tabID)
        second.emit(.agentActivity(AgentActivityReport(agent: "claude", activity: .ready, sessionID: "shared")))

        XCTAssertEqual(fixture.savedSession?.sessionID, "shared")
        XCTAssertEqual(fixture.savedSession(of: secondTabID)?.sessionID, "shared")

        fixture.model.closeTab(secondTabID)
        XCTAssertEqual(fixture.savedSession?.sessionID, "shared")
    }

    // MARK: - Recovery

    func testAPaneRestoredWithoutItsResumeCommandHasNoConversationToKeep() throws {
        // "Restore agent sessions" is off. The pane comes back to a prompt, and the doc says a
        // pane at its prompt has left its conversation.
        let fixture = try makeFixture(isActive: false)
        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = false }
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertNil(relaunched.engine.configurations.first?.initialCommand)
        XCTAssertNil(relaunched.savedSession)
    }

    func testTheRestoreSettingIsReadAtRelaunchNotAtQuit() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = false }
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.model.persistTerminalSnapshots()

        // Turned back on before the relaunch, in Settings or by editing the file.
        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = true }
        fixture.model.persistWorkspaceStore()
        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "claude --resume 'abc'")
    }

    func testANamedPaneWithNothingToResumeComesBackToItsPlainLabel() throws {
        // With recovery disabled, a prompt must not keep the conversation's title.
        let fixture = try makeFixture(isActive: false)
        fixture.model.updateGlobalSettings { $0.restoresAgentSessions = false }
        fixture.session.activeForegroundProcessName = "codex"
        fixture.emit(.ready, agent: "codex", session: "abc")
        fixture.title("✳ Fix the build")
        XCTAssertEqual(fixture.displayTitle, "Fix the build")
        XCTAssertNotNil(fixture.savedSession)
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertNil(relaunched.engine.configurations.first?.initialCommand)
        XCTAssertEqual(relaunched.displayTitle, "Terminal")
    }

    func testAClaudeConversationComesBackUnderTheProfileItRanIn() throws {
        let fixture = try makeFixture(isActive: false)
        let profile = URL(fileURLWithPath: "/Users/someone/.claude-accounts/work-b", isDirectory: true)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.session.emit(.agentActivity(AgentActivityReport(
            agent: "claude", activity: .ready, sessionID: "abc", claudeConfiguration: .directory(profile))))
        // A report that cannot name its profile, such as one from an older hook, keeps the saved one.
        fixture.emit(.working, session: "abc")
        XCTAssertEqual(fixture.savedSession?.claudeConfiguration, .directory(profile))
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand,
                       "CLAUDE_CONFIG_DIR='/Users/someone/.claude-accounts/work-b' claude --resume 'abc'")
    }

    func testAConversationComesBackNamedAndReadyRatherThanWorking() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.activeForegroundProcessName = "claude"
        fixture.emit(.working, session: "abc")
        fixture.model.renameTab(fixture.tabID, in: fixture.tabGroupID, title: "Fix the build")
        fixture.model.persistTerminalSnapshots()
        fixture.model.persistWorkspaceStore()

        let relaunched = try makeFixture(in: fixture.directory, isActive: false)

        XCTAssertEqual(relaunched.engine.configurations.first?.initialCommand, "claude --resume 'abc' --name 'Fix the build'")
        XCTAssertNil(relaunched.model.agentAttention(forTab: fixture.tabID), "a cook that survived a relaunch would point at nothing")
        XCTAssertTrue(relaunched.model.liveAgentTabs.isEmpty, "nothing has reported yet")
    }

    func testRestoredFinishedSnapshotDoesNotReopenReadCompletionOrChangeHistory() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.finished, session: "restored")
        fixture.model.markAsRead(tabID: fixture.tabID)
        let history = fixture.model.agentInbox.history
        fixture.session.emit(.restoredAgentActivity(AgentActivityReport(agent: "claude",
            activity: .finished, sessionID: "restored")))
        XCTAssertEqual(fixture.model.agentInbox.history, history,
                       "A helper attachment must not file another event with a fresh timestamp")
        XCTAssertNil(fixture.model.agentActivity(forTab: fixture.tabID))
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID))
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "claude")
    }

    func testRestoredFinishedSnapshotPreservesExistingUnreadEventIdentity() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.finished, session: "restored")
        let history = fixture.model.agentInbox.history
        fixture.session.emit(.restoredAgentActivity(AgentActivityReport(agent: "claude",
            activity: .finished, sessionID: "restored")))
        XCTAssertEqual(fixture.model.agentInbox.history, history)
        XCTAssertEqual(fixture.model.agentActivity(forTab: fixture.tabID), .finished)
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .finished)
    }

    func testRestoredPendingPermissionsRebuildStateWithoutFilingFreshQuestions() throws {
        let fixture = try makeFixture(isActive: false)
        let first = String(repeating: "a", count: 64), second = String(repeating: "b", count: 64)
        for tool in [first, second] {
            fixture.session.emit(.restoredAgentActivity(AgentActivityReport(agent: "codex",
                activity: .awaitingInput, sessionID: "restored", toolRequestID: tool)))
        }
        XCTAssertTrue(fixture.model.agentInbox.history.isEmpty)
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput)
        XCTAssertEqual(fixture.model.liveAgentTabs[fixture.tabID], "codex")
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "codex", activity: .working,
            sessionID: "restored", toolRequestID: first)))
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput,
                       "Restoring must retain the other pending permission request")
        fixture.session.emit(.agentActivity(AgentActivityReport(agent: "codex", activity: .working,
            sessionID: "restored", toolRequestID: second)))
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working)
        fixture.emit(.finished, agent: "codex", session: "restored")
        XCTAssertEqual(fixture.model.agentInbox.history.count, 1, "A later live completion remains a new event")
    }

    func testClaudesStatusReportsCatchWhatTheHooksMiss() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.ready, session: "a")
        fixture.emit(.working, session: "a")

        fixture.session.emit(.programStatus(ProgramStatusReport(state: .blocked, app: "claude-code", kind: "permission")))
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .awaitingInput, "a permission prompt")

        fixture.session.emit(.programStatus(ProgramStatusReport(state: .working, app: "claude-code", message: "Running tests")))
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .working, "the prompt was answered")
        XCTAssertEqual(fixture.model.agentStatusLines[fixture.tabID], "Running tests")
        XCTAssertNotNil(fixture.model.agentLastChangeDates[fixture.tabID], "a working row has an age")

        fixture.session.emit(.programStatus(ProgramStatusReport(state: .idle, app: "claude-code")))
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID), "an interrupted turn is not working")
        XCTAssertNil(fixture.model.agentStatusLines[fixture.tabID])
        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "the conversation stays with the hooks")
    }

    func testStatusReportsAgreeingWithHooksFileNothingTwice() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.working, session: "a")
        fixture.emit(.finished, session: "a")
        let filed = fixture.model.agentInbox.history.count

        fixture.session.emit(.programStatus(ProgramStatusReport(state: .done, app: "claude-code", message: "Tests pass")))
        XCTAssertEqual(fixture.model.agentInbox.history.count, filed, "the hook already filed this turn")
        XCTAssertEqual(fixture.model.agentAttention(forTab: fixture.tabID), .finished)
    }

    func testAHookAfterAStatusReportFilesNothingTwice() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.emit(.working, session: "a")
        let filed = fixture.model.agentInbox.history.count

        fixture.session.emit(.programStatus(ProgramStatusReport(state: .done, app: "claude-code")))
        XCTAssertEqual(fixture.model.agentInbox.history.count, filed + 1, "the report files the turn")
        fixture.emit(.finished, session: "a")
        XCTAssertEqual(fixture.model.agentInbox.history.count, filed + 1, "the hook for the same turn files nothing")
        XCTAssertEqual(fixture.savedSession?.sessionID, "a", "the hook still records its conversation")

        fixture.emit(.working, session: "a")
        fixture.emit(.finished, session: "a")
        XCTAssertEqual(fixture.model.agentInbox.history.count, filed + 2, "the next turn files again")
    }

    func testTheInboxButtonSwitchesTheSidebarOnlyWhenTheSettingIsOn() throws {
        let model = try makeFixture(isActive: true).model
        model.showSessionInbox(inSidebar: false)
        XCTAssertTrue(model.isSessionInboxPresented, "without the setting the inbox is a sheet")
        XCTAssertFalse(model.isSidebarInboxShown)

        model.isSessionInboxPresented = false
        model.isSidebarVisible = false
        model.showSessionInbox(inSidebar: true)
        XCTAssertTrue(model.isSidebarInboxShown)
        XCTAssertTrue(model.isSidebarVisible, "a hidden sidebar opens to show the inbox")
        XCTAssertFalse(model.isSessionInboxPresented)

        model.showSessionInbox(inSidebar: true)
        XCTAssertFalse(model.isSidebarInboxShown, "the button switches back to the workspaces")
    }

    func testAResumedConversationIsNotNewlyFinished() throws {
        let fixture = try makeFixture(isActive: false)
        fixture.session.emit(.programStatus(ProgramStatusReport(state: .done, app: "claude-code")))
        XCTAssertNil(fixture.model.agentAttention(forTab: fixture.tabID))
        XCTAssertTrue(fixture.model.agentInbox.history.isEmpty)
    }

    // MARK: - Fixture

    @MainActor
    private struct Fixture {
        let model: AppModel
        let engine: CapturingEngine
        let session: CapturingSession
        let directory: URL
        let workspaceID: WorkspaceID
        let tabGroupID: TabGroupID
        let tabID: TabID

        var savedSession: AgentSessionHandle? {
            savedSession(of: tabID)
        }

        func terminalSessionID() throws -> TerminalSessionID {
            try XCTUnwrap(model.tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession?.id)
        }

        func savedSession(of tabID: TabID) -> AgentSessionHandle? {
            model.tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession?.agentSession
        }

        var displayTitle: String? {
            model.tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
                .map { $0.customTitle ?? $0.automaticDisplayTitle }
        }

        func emit(_ activity: AgentActivity, agent: String = "claude", session sessionID: String) {
            session.emit(.agentActivity(AgentActivityReport(agent: agent, activity: activity, sessionID: sessionID)))
        }

        func title(_ title: String) {
            session.emit(.titleChanged(title))
        }
    }

    private func makeFixture(in existing: URL? = nil, isActive: Bool) throws -> Fixture {
        let directory: URL
        if let existing {
            directory = existing
        } else {
            directory = FileManager.default.temporaryDirectory
                .appending(path: "myterm-agent-lifecycle-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            directories.append(directory)
        }
        let engine = CapturingEngine()
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            makeAgentNotificationPoster: { RecordingNotificationPoster() },
            isApplicationActive: { isActive }
        )
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.orderedGroups.first)
        let session = try XCTUnwrap(engine.sessions.first)
        return Fixture(
            model: model,
            engine: engine,
            session: session,
            directory: directory,
            workspaceID: workspace.id,
            tabGroupID: group.id,
            tabID: group.selectedTabID
        )
    }
}

@MainActor
private final class CapturingEngine: TerminalEngine {
    private(set) var configurations: [TerminalSessionConfiguration] = []
    private(set) var sessions: [CapturingSession] = []

    func makeSession(configuration: TerminalSessionConfiguration) throws -> any TerminalProcessSession {
        configurations.append(configuration)
        let session = CapturingSession()
        sessions.append(session)
        return session
    }
}

@MainActor
private final class CapturingSession: TerminalProcessSession {
    var isRunning = false
    var isStarting = false
    var isTransportAttached = true
    var activeForegroundProcessName: String?
    var shellProcessID: pid_t?
    var onEvent: (@MainActor (TerminalSessionEvent) -> Void)?

    func terminalView() -> NSView { NSView() }
    func start() throws { isRunning = true }
    func resize(columns: Int, rows: Int) {}
    func focus() {}
    func terminate() { isRunning = false }
    func emit(_ event: TerminalSessionEvent) { onEvent?(event) }

    private(set) var restoreCommands: [(command: String?, directory: URL?)] = []
    private(set) var rearmIDs: [String?] = []
    func setRestoreCommand(_ command: String?, directory: URL?, rearmID: String?) {
        restoreCommands.append((command, directory))
        rearmIDs.append(rearmID)
    }
}
