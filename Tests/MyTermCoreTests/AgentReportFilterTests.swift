import XCTest
@testable import MyTermCore

final class AgentReportFilterTests: XCTestCase {
    func testCodexQuestionAndPermissionSettleIndependentlyAfterReattach() {
        let question = String(repeating: "a", count: 64)
        let command = String(repeating: "b", count: 64)
        func event(_ activity: AgentActivity, call: String? = nil, tool: String? = nil) -> AgentActivityReport {
            .init(agent: "codex", activity: activity, sessionID: "session", toolRequestID: tool,
                  turnID: "turn", toolCallID: call)
        }
        var host = AgentReportFilter()
        XCTAssertNotNil(host.process(event(.awaitingInput, call: question, tool: question)))
        XCTAssertNil(host.process(event(.awaitingInput, call: question, tool: question)))
        XCTAssertNotNil(host.process(event(.awaitingInput, tool: command)))
        XCTAssertNil(host.process(event(.working, tool: command)))
        XCTAssertEqual(host.restorationReports.map(\.toolCallID), [question])

        var restored = AgentReportFilter()
        for report in host.restorationReports { XCTAssertNotNil(restored.process(report)) }
        XCTAssertNil(restored.process(event(.working, tool: command)))
        XCTAssertNotNil(restored.process(event(.working, call: question, tool: question)))
        XCTAssertNil(restored.process(event(.awaitingInput, call: question, tool: question)))
        XCTAssertTrue(restored.pendingReports.isEmpty)
    }

    func testCodexInterruptionAndLateCallbacksCannotClearOrReviveAnotherTurn() {
        let call = String(repeating: "a", count: 64)
        func event(_ activity: AgentActivity, _ turn: String, start: Bool = false, captured: Double,
                   callID: String? = nil) -> AgentActivityReport {
            .init(agent: "codex", activity: activity, sessionID: "session", turnID: turn,
                  beginsTurn: start, toolCallID: callID, capturedAt: captured)
        }
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(event(.working, "first", start: true, captured: 1)))
        XCTAssertNotNil(filter.process(event(.awaitingInput, "first", captured: 2, callID: call)))
        XCTAssertEqual(filter.process(event(.ready, "first", captured: 3))?.activity, .ready)
        XCTAssertNil(filter.process(event(.awaitingInput, "first", captured: 2, callID: call)))
        XCTAssertNotNil(filter.process(event(.working, "second", start: true, captured: 4)))
        XCTAssertNotNil(filter.process(event(.awaitingInput, "second", captured: 5, callID: call)))
        XCTAssertNil(filter.process(event(.working, "first", start: true, captured: 1)))
        XCTAssertNil(filter.process(event(.ready, "first", captured: 6)))
        XCTAssertEqual(filter.pendingReports.map(\.turnID), ["second"])
    }

    private func snapshot(_ activity: AgentActivity, _ sequence: Int, at time: Double, turn: String = "turn",
                          session: String = "session", starts: Bool = false) -> AgentActivityReport {
        .init(agent: "claude", activity: activity, sessionID: session, turnID: turn, beginsTurn: starts,
              capturedAt: time, isNativeClaudeEvent: true, observerSequence: sequence)
    }

    private func classicClaude(_ activity: AgentActivity, at time: Double, starts: Bool = false) -> AgentActivityReport {
        .init(agent: "claude", activity: activity, sessionID: "session", beginsTurn: starts, capturedAt: time)
    }

    func testObserverSnapshotsDeliveredOutOfOrderKeepTheNewestState() {
        var filter = AgentReportFilter()
        XCTAssertEqual(filter.process(snapshot(.working, 1, at: 1, starts: true))?.activity, .working)
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 3, at: 3))?.activity, .awaitingInput)
        XCTAssertNil(filter.process(snapshot(.working, 2, at: 2)), "an older snapshot that arrives late describes the past")
        XCTAssertEqual(filter.pendingReports.map(\.observerSequence), [3])
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 3, at: 3)), "a repeat changes nothing")
        XCTAssertEqual(filter.process(snapshot(.working, 4, at: 4))?.activity, .working)
        XCTAssertTrue(filter.pendingReports.isEmpty)
        XCTAssertEqual(filter.process(snapshot(.finished, 5, at: 5))?.activity, .finished)
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 6, at: 6)), "native completion is final for its turn")
    }

    func testClassicNotificationsCannotStrandOrOverrideAnObservedTurn() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        XCTAssertNil(filter.process(classicClaude(.awaitingInput, at: 2)), "the mod reports the same dialog")
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 2, at: 3))?.activity, .awaitingInput)
        XCTAssertEqual(filter.process(snapshot(.working, 3, at: 4))?.activity, .working)
        XCTAssertNil(filter.process(classicClaude(.awaitingInput, at: 2.5)), "a delayed duplicate cannot reopen the wait")
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testALateSnapshotOfAnAnsweredCallCannotClearADialogThatOpenedAfterIt() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        // A's wait (2) is overtaken by its answer (3); then dialog B opens (4).
        XCTAssertNil(filter.process(snapshot(.working, 3, at: 3)), "still working")
        XCTAssertNil(filter.process(classicClaude(.awaitingInput, at: 3.5)))
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 4, at: 4))?.activity, .awaitingInput)
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 2, at: 2)), "A's delayed wait")
        XCTAssertNil(filter.process(snapshot(.working, 3, at: 3)), "A's answer again")
        XCTAssertEqual(filter.pendingReports.count, 1, "B is still open")
    }

    func testAClassicDialogBeforeTheObserverTakesOverIsNotClearedByAnEarlierSnapshot() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, turn: "one", starts: true)))
        XCTAssertNotNil(filter.process(snapshot(.finished, 2, at: 2, turn: "one")))
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 5))?.activity, .awaitingInput,
                       "no observed turn is running, so the classic hook is all there is")
        XCTAssertNil(filter.process(snapshot(.working, 1, at: 4, turn: "two", starts: true)),
                     "captured before the dialog opened")
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertEqual(filter.process(snapshot(.working, 3, at: 6, turn: "two"))?.activity, .working,
                       "the observer saw the turn after the dialog and owns it from here")
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testAPreviousTurnsSnapshotCannotApplyToTheNextTurn() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, turn: "one", starts: true)))
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 5, turn: "two", starts: true)))
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 2, at: 2, turn: "one")))
        XCTAssertNil(filter.process(snapshot(.finished, 3, at: 3, turn: "one")))
        XCTAssertNil(filter.process(snapshot(.working, 1, at: 1, turn: "one", starts: true)))
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 2, at: 6, turn: "two"))?.activity, .awaitingInput)
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 4, at: 9, turn: "three"))?.activity, .awaitingInput,
                       "a turn whose start was lost is taken from its first newer snapshot")
    }

    func testObservedSnapshotsRebuildTheirStateAfterReattach() {
        var host = AgentReportFilter()
        _ = host.process(snapshot(.working, 1, at: 1, starts: true))
        _ = host.process(snapshot(.awaitingInput, 2, at: 2))
        var restored = AgentReportFilter()
        XCTAssertEqual(host.restorationReports.count, 1)
        for report in host.restorationReports {
            XCTAssertEqual(restored.process(report)?.activity, .awaitingInput)
        }
        XCTAssertNil(restored.process(snapshot(.working, 1, at: 1, starts: true)), "replayed history is older than the restored state")
        XCTAssertEqual(restored.process(snapshot(.working, 3, at: 3))?.activity, .working)
        XCTAssertTrue(restored.restorationReports.allSatisfy { $0.activity != .awaitingInput })
        XCTAssertEqual(restored.process(snapshot(.finished, 4, at: 4))?.activity, .finished)
        XCTAssertTrue(restored.restorationReports.isEmpty)
    }

    func testEventReportsFromAnOlderModLeaveThePaneToTheClassicHooks() {
        var filter = AgentReportFilter()
        XCTAssertNil(filter.process(.init(agent: "claude", activity: .awaitingInput, sessionID: "session", turnID: "turn",
                                          toolCallID: String(repeating: "a", count: 64), capturedAt: 1, isNativeClaudeEvent: true)))
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 2))?.activity, .awaitingInput)
        XCTAssertNil(filter.process(.init(agent: "claude", activity: .working, sessionID: "session", turnID: "turn",
                                          toolCallID: String(repeating: "a", count: 64), capturedAt: 3, isNativeClaudeEvent: true)))
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 4))?.activity, .finished)
    }

    func testAClassicNotificationAfterStopIsNotClearedByAnOlderStop() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(classicClaude(.working, at: 1, starts: true)))
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 3))?.activity, .finished)
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 5))?.activity, .awaitingInput,
                       "a stop hook kept the turn going and it asked")
        XCTAssertNil(filter.process(classicClaude(.finished, at: 4)), "a Stop from before the question")
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 6))?.activity, .finished)
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testAStopHookCanContinueAnObservedTurnButNativeCompletionIsFinal() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 3))?.activity, .finished)
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 2, at: 2)), "captured before the Stop")
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 3, at: 4))?.activity, .awaitingInput,
                       "the stop hook continued the turn")
        XCTAssertNil(filter.process(classicClaude(.finished, at: 3.5)), "an older Stop cannot settle the new question")
        XCTAssertEqual(filter.process(snapshot(.finished, 4, at: 5))?.activity, .finished)
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 5, at: 6)))
        XCTAssertNil(filter.process(classicClaude(.finished, at: 4.5)))
    }

    func testAStopHookCanContinueTheSameCodexTurnButCompletionIsFinal() {
        var filter = AgentReportFilter()
        func report(_ activity: AgentActivity, at time: Double, start: Bool = false) -> AgentActivityReport {
            .init(agent: "codex", activity: activity, sessionID: "session", turnID: "turn", beginsTurn: start, capturedAt: time)
        }
        _ = filter.process(report(.working, at: 1, start: true))
        _ = filter.process(report(.finished, at: 3))
        XCTAssertNil(filter.process(report(.awaitingInput, at: 2)))
        XCTAssertEqual(filter.process(report(.awaitingInput, at: 4))?.activity, .awaitingInput)
        XCTAssertEqual(filter.process(report(.ready, at: 5))?.activity, .ready)
        XCTAssertNil(filter.process(report(.awaitingInput, at: 6)))
    }

    func testClaudeClassicWaitStillWorksWhenTheObserverDoesNotCoverTheTurn() {
        var filter = AgentReportFilter()
        _ = filter.process(snapshot(.working, 1, at: 1, turn: "one", starts: true))
        _ = filter.process(snapshot(.finished, 2, at: 2, turn: "one"))
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 3))?.activity, .awaitingInput)
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 4))?.activity, .finished)
    }

    func testAClassicPromptStartsTheNextTurnAndTheObserverPicksItUp() {
        var filter = AgentReportFilter()
        _ = filter.process(snapshot(.working, 1, at: 1, turn: "one", starts: true))
        _ = filter.process(snapshot(.finished, 2, at: 2, turn: "one"))
        XCTAssertEqual(filter.process(classicClaude(.working, at: 3, starts: true))?.activity, .working)
        XCTAssertEqual(filter.process(snapshot(.working, 1, at: 4, turn: "two", starts: true))?.turnID, "two",
                       "a turn's start is always passed on, so a cached latest report names the turn")
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 2, at: 5, turn: "two"))?.activity, .awaitingInput)
        XCTAssertNil(filter.process(classicClaude(.working, at: 2.5, starts: true)), "a late prompt is not a new turn")
        XCTAssertEqual(filter.pendingReports.count, 1)
    }

    func testARetriedInterruptionOfAnOldTurnCannotOverrideANewerClassicPrompt() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, turn: "old", starts: true)))
        XCTAssertEqual(filter.process(classicClaude(.working, at: 10, starts: true))?.beginsTurn, true,
                       "a turn the mod could not observe")
        XCTAssertTrue(filter.restorationReports.isEmpty, "the classic prompt replaced the observed turn")
        XCTAssertNil(filter.process(snapshot(.ready, 3, at: 8, turn: "old")),
                     "the old turn's interruption, resent late but dated when it was taken")
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 11))?.activity, .awaitingInput)
    }

    func testARepeatedStopStillMovesTheBarrierForOlderReports() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(classicClaude(.working, at: 1, starts: true)))
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 3))?.activity, .finished)
        XCTAssertNil(filter.process(classicClaude(.finished, at: 6)), "already finished")
        XCTAssertNil(filter.process(classicClaude(.awaitingInput, at: 5)), "captured before the newest Stop")
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testARepeatedStopInsideAnObservedTurnKeepsTheNewest() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        XCTAssertEqual(filter.process(classicClaude(.finished, at: 3))?.activity, .finished)
        XCTAssertNil(filter.process(classicClaude(.finished, at: 6)))
        XCTAssertNil(filter.process(snapshot(.awaitingInput, 2, at: 5)), "captured before the newest Stop")
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 3, at: 7))?.activity, .awaitingInput)
    }

    func testOnlyASessionStartOrPromptMovesClassicClaudeToAnotherConversation() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        XCTAssertNotNil(filter.process(snapshot(.finished, 2, at: 2)))
        func other(_ activity: AgentActivity, at time: Double, starts: Bool = false) -> AgentActivityReport {
            .init(agent: "claude", activity: activity, sessionID: "unseen", beginsTurn: starts, capturedAt: time)
        }
        XCTAssertNil(filter.process(other(.awaitingInput, at: 3)))
        XCTAssertNil(filter.process(other(.finished, at: 4)))
        XCTAssertEqual(filter.process(classicClaude(.awaitingInput, at: 5))?.activity, .awaitingInput,
                       "the conversation the pane holds still reports")
        XCTAssertEqual(filter.process(other(.working, at: 6, starts: true))?.sessionID, "unseen", "a new prompt switches")
        XCTAssertEqual(filter.process(.init(agent: "claude", activity: .ready, sessionID: "third", capturedAt: 7))?.sessionID,
                       "third", "so does a session start")
    }

    func testASessionStartFromTheSameConversationDoesNotEndAnObservedTurn() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(snapshot(.working, 1, at: 1, starts: true)))
        XCTAssertNil(filter.process(.init(agent: "claude", activity: .ready, sessionID: "session", capturedAt: 2)),
                     "compaction restarts the session hooks while Claude keeps working")
        XCTAssertEqual(filter.process(snapshot(.awaitingInput, 2, at: 3))?.activity, .awaitingInput, "the turn is still observed")
        XCTAssertEqual(filter.process(.init(agent: "claude", activity: .ready, sessionID: "cleared", capturedAt: 4))?.sessionID,
                       "cleared", "another conversation still starts")
    }

    func testAClassicPromptReplacingAnObservedTurnIsWhatReattachRestores() {
        var host = AgentReportFilter()
        XCTAssertNotNil(host.process(snapshot(.working, 1, at: 1, turn: "old", starts: true)))
        // The mod cannot observe the next turn; only the classic prompt reports it.
        let prompt = host.process(classicClaude(.working, at: 5, starts: true))
        XCTAssertEqual(prompt?.beginsTurn, true, "a new turn is never dropped as a repeat, so the host keeps it as its latest state")
        XCTAssertTrue(host.restorationReports.isEmpty, "the old observed turn is not restored")

        // The session host restores its latest accepted report when the filter has nothing pending.
        var restored = AgentReportFilter()
        for report in host.restorationReports.isEmpty ? [prompt].compactMap({ $0 }) : host.restorationReports {
            _ = restored.process(report)
        }
        XCTAssertEqual(restored.process(classicClaude(.awaitingInput, at: 6))?.activity, .awaitingInput,
                       "classic hooks drive the restored pane")
    }

    func testAnotherConversationsSnapshotStartsItsOwnTurn() {
        var filter = AgentReportFilter()
        _ = filter.process(snapshot(.working, 1, at: 1, starts: true))
        _ = filter.process(snapshot(.awaitingInput, 2, at: 2))
        XCTAssertEqual(filter.process(snapshot(.working, 1, at: 3, turn: "other", session: "cleared", starts: true))?.sessionID,
                       "cleared")
        XCTAssertTrue(filter.pendingReports.isEmpty)
        XCTAssertNil(filter.process(snapshot(.working, 3, at: 2.5)), "the old conversation is gone")
    }

    func testClassicOnlyClaudeSettlesItsWaitAndDropsDuplicates() {
        func classic(_ activity: AgentActivity, at time: Double, start: Bool = false) -> AgentActivityReport {
            .init(agent: "claude", activity: activity, sessionID: "session", beginsTurn: start, capturedAt: time)
        }
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(classic(.working, at: 1, start: true)))
        XCTAssertNotNil(filter.process(classic(.awaitingInput, at: 2)))
        XCTAssertNotNil(filter.process(classic(.finished, at: 3)))
        XCTAssertTrue(filter.pendingReports.isEmpty)
        XCTAssertNil(filter.process(classic(.finished, at: 4)))
        XCTAssertNotNil(filter.process(classic(.working, at: 5, start: true)))
        XCTAssertNotNil(filter.process(classic(.awaitingInput, at: 6)))
        XCTAssertNotNil(filter.process(classic(.working, at: 7, start: true)), "a new prompt ends the wait")
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testAPreviousTurnsLateReportsCannotApplyToAClassicOnlyTurnThatStarted() {
        func classic(_ activity: AgentActivity, at time: Double, start: Bool = false) -> AgentActivityReport {
            .init(agent: "claude", activity: activity, sessionID: "session", beginsTurn: start, capturedAt: time)
        }
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(classic(.working, at: 1, start: true)))
        XCTAssertNotNil(filter.process(classic(.awaitingInput, at: 2)))
        XCTAssertNotNil(filter.process(classic(.working, at: 5, start: true)))
        XCTAssertNil(filter.process(classic(.awaitingInput, at: 4)), "a notification from before the new prompt")
        XCTAssertNil(filter.process(classic(.finished, at: 3)), "a Stop from before the new prompt")
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testAWorkStartWithoutACaptureTimeDoesNotProveItCameAfterADialog() {
        let role = String(repeating: "a", count: 64)
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "turn", beginsTurn: true)))
        XCTAssertNotNil(filter.process(.init(agent: "grok", activity: .awaitingInput, sessionID: "session", toolRequestID: role, capturedAt: 5)))
        XCTAssertNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", toolRequestID: role,
                                          isWorkStart: true, toolCallID: String(repeating: "b", count: 64))))
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", toolRequestID: role,
                                          isWorkStart: true, toolCallID: String(repeating: "c", count: 64), capturedAt: 4)),
                     "delivered after the dialog but captured before it")
        XCTAssertEqual(filter.pendingReports.count, 1)
    }

    func testQuestionSurvivesStatusUpdatesAndAnotherApprovalCompleting() {
        var filter = AgentReportFilter()
        let question = String(repeating: "a", count: 64)
        let permission = String(repeating: "b", count: 64)
        func report(_ activity: AgentActivity, _ tool: String? = nil) -> AgentActivityReport {
            AgentActivityReport(agent: "antigravity", activity: activity, sessionID: "session", toolRequestID: tool)
        }
        XCTAssertNotNil(filter.process(report(.awaitingInput, question)))
        XCTAssertNil(filter.process(report(.awaitingInput, question)))
        XCTAssertNotNil(filter.process(report(.awaitingInput, permission)))
        XCTAssertNil(filter.process(report(.working, permission)))
        XCTAssertNil(filter.process(report(.working)))
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertNotNil(filter.process(report(.working, question)))
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testLateGrokReportsDoNotSettleANewerPromptAndNewSessionsResetState() {
        var filter = AgentReportFilter()
        func report(_ activity: AgentActivity, _ turn: String, starts: Bool = false, session: String = "session") -> AgentActivityReport {
            AgentActivityReport(agent: "grok", activity: activity, sessionID: session, turnID: turn, beginsTurn: starts)
        }
        XCTAssertNotNil(filter.process(report(.working, "one", starts: true)))
        XCTAssertNotNil(filter.process(report(.working, "two", starts: true)))
        XCTAssertNil(filter.process(report(.finished, "one")))
        XCTAssertNotNil(filter.process(report(.finished, "two")))
        XCTAssertNil(filter.process(report(.finished, "two")))
        XCTAssertNotNil(filter.process(report(.finished, "one", session: "another-session")))
    }

    func testNewAgentResumeCommandsAndMetadataRoundTrip() throws {
        for (agent, expected) in [("antigravity", "agy --conversation 'conversation'"), ("grok", "grok --resume 'conversation'")] {
            let handle = try XCTUnwrap(AgentSessionHandle(agent: agent, sessionID: "conversation"))
            XCTAssertEqual(AgentSessionResume.command(for: handle), expected)
            let title = Data("A renamed session".utf8).base64EncodedString()
            let report = try XCTUnwrap(AgentActivityMarker.report(fromPayload:
                "agent=\(agent);event=working;session=conversation;title64=\(title);turn=prompt-1;turn_start=1"))
            XCTAssertEqual(report.sessionTitle, "A renamed session")
            XCTAssertEqual(report.turnID, "prompt-1")
            XCTAssertTrue(report.beginsTurn)
            XCTAssertEqual(try JSONDecoder().decode(AgentActivityReport.self, from: JSONEncoder().encode(report)), report)
        }
        XCTAssertEqual(AgentIdentity(agentName: "AGY"), .antigravity)
        XCTAssertEqual(AgentIdentity(agentName: "GROK"), .grok)
        XCTAssertEqual(AgentIdentity(agentName: "grok-macos-aarch"), .grok)
    }

    func testIdleSnapshotsClearCancelledQuestionsWithoutInventingAStartupCompletion() throws {
        var filter = AgentReportFilter()
        func report(_ activity: AgentActivity, snapshot: Bool = false, tool: String? = nil) -> AgentActivityReport {
            AgentActivityReport(agent: "antigravity", activity: activity, sessionID: "session", toolRequestID: tool,
                                isStatusSnapshot: snapshot, isWorkStart: activity == .working && !snapshot)
        }
        XCTAssertEqual(filter.process(report(.finished, snapshot: true))?.activity, .ready)
        XCTAssertNotNil(filter.process(report(.working)))
        XCTAssertNotNil(filter.process(report(.awaitingInput, tool: String(repeating: "a", count: 64))))
        XCTAssertEqual(filter.process(report(.finished, snapshot: true))?.activity, .finished)
        XCTAssertTrue(filter.pendingReports.isEmpty)
        XCTAssertNil(filter.process(report(.working, snapshot: true)), "A delayed busy callback cannot revive a finished turn")
        XCTAssertNotNil(filter.process(report(.working)), "The next invocation starts real work")
    }

    func testLateToolCompletionAndMissingSessionCannotOverwriteGrokAttention() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "one", beginsTurn: true)))
        XCTAssertNotNil(filter.process(.init(agent: "grok", activity: .finished, sessionID: "session", turnID: "one")))
        XCTAssertNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session")))
        XCTAssertNil(filter.process(.init(agent: "grok", activity: .working)))
    }

    func testGrokTitlesKeepTheIdleConversationNameAndDiscardBusyDecoration() {
        XCTAssertEqual(AgentSessionTitle.sanitized("Fix tabs - keep names - grok", agentName: "grok"), "Fix tabs - keep names")
        XCTAssertNil(AgentSessionTitle.sanitized("⠹ - Running hooks - Fix tabs - grok", agentName: "grok"))
        XCTAssertNil(AgentSessionTitle.sanitized("grok", agentName: "grok"))
    }

    func testAntigravityChildHooksCannotReplaceTheParentConversation() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(.init(agent: "antigravity", activity: .working, sessionID: "parent", isStatusSnapshot: true)))
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .awaitingInput, sessionID: "child")))
        XCTAssertNotNil(filter.process(.init(agent: "antigravity", activity: .ready, sessionID: "new-parent", isStatusSnapshot: true)))
        XCTAssertNotNil(filter.process(.init(agent: "antigravity", activity: .working, sessionID: "new-parent")))
    }

    func testPendingGrokQuestionsCarryTheirTurnAcrossReattachment() throws {
        var host = AgentReportFilter()
        _ = host.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "one", beginsTurn: true))
        _ = host.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "two", beginsTurn: true))
        _ = host.process(.init(agent: "grok", activity: .awaitingInput, sessionID: "session", toolRequestID: String(repeating: "a", count: 64)))
        let pending = try XCTUnwrap(host.pendingReports.first)
        XCTAssertEqual(pending.turnID, "two")
        var restored = AgentReportFilter()
        XCTAssertNotNil(restored.process(pending))
        XCTAssertNil(restored.process(.init(agent: "grok", activity: .finished, sessionID: "session", turnID: "one")))
        XCTAssertEqual(restored.pendingReports.count, 1)
    }

    func testGrokContinuationStartsNewWorkWithoutRevivingLateCompletions() throws {
        var filter = AgentReportFilter()
        _ = filter.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "one", beginsTurn: true))
        _ = filter.process(.init(agent: "grok", activity: .finished, sessionID: "session", turnID: "one"))
        XCTAssertNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "one")))
        let call = String(repeating: "b", count: 64)
        let continuation = AgentActivityReport(agent: "grok", activity: .working, sessionID: "session", turnID: "one", isWorkStart: true, toolCallID: call, capturedAt: 42)
        XCTAssertEqual(try JSONDecoder().decode(AgentActivityReport.self, from: JSONEncoder().encode(continuation)), continuation)
        XCTAssertNotNil(filter.process(continuation))
        XCTAssertNotNil(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "one", toolCallID: call)))
    }

    func testRestoredCompletionsSurviveIdleSnapshotsAndStaleIdleCannotFinishANewerTurn() {
        var filter = AgentReportFilter()
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session"))?.activity, .finished)
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", isStatusSnapshot: true))?.activity, .finished)
        var grok = AgentReportFilter()
        XCTAssertEqual(grok.process(.init(agent: "grok", activity: .finished, sessionID: "session", isStatusSnapshot: true))?.activity, .finished)
        _ = grok.process(.init(agent: "grok", activity: .working, sessionID: "session", turnID: "two", beginsTurn: true))
        XCTAssertNil(grok.process(.init(agent: "grok", activity: .finished, sessionID: "session", turnID: "one", isStatusSnapshot: true)))
        let idle = grok.process(.init(agent: "grok", activity: .finished, sessionID: "session", isStatusSnapshot: true))
        XCTAssertEqual(idle?.activity, .finished)
        XCTAssertEqual(idle?.turnID, "two", "The delayed fallback belongs to the same completion, so it must not create another inbox event")
    }

    func testParallelGrokPermissionsRemainWaitingUntilTheirToolsCompleteAfterReattachment() {
        let role = String(repeating: "a", count: 64)
        let first = String(repeating: "b", count: 64)
        let second = String(repeating: "c", count: 64)
        let automatic = String(repeating: "d", count: 64)
        func tool(_ id: String, start: Bool) -> AgentActivityReport {
            .init(agent: "grok", activity: .working, sessionID: "session", toolRequestID: role,
                  isWorkStart: start, toolCallID: id)
        }
        var host = AgentReportFilter()
        _ = host.process(tool(first, start: true))
        _ = host.process(tool(second, start: true))
        _ = host.process(tool(automatic, start: true))
        _ = host.process(.init(agent: "grok", activity: .awaitingInput, sessionID: "session", toolRequestID: role))
        XCTAssertNil(host.process(tool(automatic, start: false)))
        XCTAssertNil(host.process(tool(first, start: false)))
        XCTAssertEqual(host.pendingReports.count, 1)
        var restored = AgentReportFilter()
        for report in host.restorationReports { _ = restored.process(report) }
        XCTAssertEqual(restored.pendingReports.count, 1)
        XCTAssertEqual(restored.process(tool(second, start: false))?.activity, .working)
        XCTAssertTrue(restored.pendingReports.isEmpty)
    }

    func testOpaqueTurnIDsAreDistinctFromRecoveryIdentifiers() {
        let opaque = "client/session:🫖;id\n" + String(repeating: "x", count: 100)
        let report = AgentActivityReport(agent: "grok", activity: .working, sessionID: opaque, turnID: opaque)
        XCTAssertNil(report.sessionID)
        XCTAssertEqual(report.turnID, opaque)
        let largeID = String(repeating: "x", count: 10_000)
        let large = AgentActivityReport(agent: "grok", activity: .working, turnID: largeID)
        XCTAssertEqual(large.turnID, largeID)
    }

    func testAntigravityStatusStartsWorkWithoutHooksAndRejectsOlderCallbacks() throws {
        func snapshot(_ activity: AgentActivity, at time: Double) -> AgentActivityReport {
            .init(agent: "antigravity", activity: activity, sessionID: "session", isStatusSnapshot: true, capturedAt: time)
        }
        var filter = AgentReportFilter()
        let ready = try XCTUnwrap(filter.process(snapshot(.finished, at: 1)))
        XCTAssertEqual(ready.activity, .ready)
        var restored = AgentReportFilter()
        _ = restored.process(ready.replacingActivity(.ready, isStatusSnapshot: false))
        XCTAssertNil(restored.process(snapshot(.working, at: 0.5)), "A restored ready snapshot must retain its capture barrier")
        XCTAssertEqual(filter.process(snapshot(.working, at: 2))?.activity, .working)
        XCTAssertEqual(filter.process(snapshot(.finished, at: 4))?.activity, .finished)
        XCTAssertNil(filter.process(snapshot(.working, at: 3)))
        XCTAssertEqual(filter.process(snapshot(.working, at: 5))?.activity, .working)
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", capturedAt: 4.5)))
        XCTAssertEqual(filter.process(snapshot(.finished, at: 6))?.activity, .finished)
        let permission = String(repeating: "e", count: 64)
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .awaitingInput, sessionID: "session", toolRequestID: permission, isStatusSnapshot: true, capturedAt: 7))?.activity, .awaitingInput)
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .awaitingInput, sessionID: "session", isStatusSnapshot: true, capturedAt: 6.5)))
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .working, sessionID: "session", toolRequestID: permission, isStatusSnapshot: true, capturedAt: 8))?.activity, .working)
    }

    func testCompletionCanResolveAWaitWhenTheToolStartWasNotRecorded() {
        var filter = AgentReportFilter()
        let role = String(repeating: "a", count: 64)
        _ = filter.process(.init(agent: "grok", activity: .awaitingInput, sessionID: "session", toolRequestID: role))
        XCTAssertEqual(filter.process(.init(agent: "grok", activity: .working, sessionID: "session", toolRequestID: role,
                                           toolCallID: String(repeating: "b", count: 64)))?.activity, .working)
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testStatusSnapshotsCannotOverrideANewerWorkStart() {
        var filter = AgentReportFilter()
        _ = filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", isStatusSnapshot: true, capturedAt: 1))
        XCTAssertNotNil(filter.process(.init(agent: "antigravity", activity: .working, sessionID: "session", isWorkStart: true, capturedAt: 3)))
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", isStatusSnapshot: true, capturedAt: 2)))
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .awaitingInput, sessionID: "session", isStatusSnapshot: true, capturedAt: 2.5)))
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", capturedAt: 2.75)))
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "session", isStatusSnapshot: true, capturedAt: 4))?.activity, .finished)
        XCTAssertEqual(filter.process(.init(agent: "antigravity", activity: .finished, sessionID: "new-session", isStatusSnapshot: true, capturedAt: 5))?.activity, .ready)
        XCTAssertNil(filter.process(.init(agent: "antigravity", activity: .working, sessionID: "session", isStatusSnapshot: true, capturedAt: 4.9)))
    }
}
