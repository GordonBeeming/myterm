import XCTest
@testable import MyTermCore

/// A permission dialog that is declined, or answered by another hook, never reports its tool
/// finishing. The wait clears on the next progress in the same turn instead, and never while a
/// dialog could still be open.
final class AgentNextProgressTests: XCTestCase {
    private let first = String(repeating: "a", count: 64)
    private let second = String(repeating: "b", count: 64)
    private let question = String(repeating: "c", count: 64)

    private func codex(_ activity: AgentActivity, tool: String? = nil, call: String? = nil,
                       at time: Double, starts: Bool = false) -> AgentActivityReport {
        .init(agent: "codex", activity: activity, sessionID: "session", toolRequestID: tool ?? call,
              turnID: "turn", beginsTurn: starts, toolCallID: call, capturedAt: time)
    }

    func testCodexCommandFinishingNeverClearsADifferentCommandsPermission() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(codex(.working, at: 1, starts: true)))
        XCTAssertNotNil(filter.process(codex(.awaitingInput, tool: first, at: 2)))
        XCTAssertNil(filter.process(codex(.working, tool: second, at: 3)),
                     "without tool starts, an already-running command finishing looks the same")
        XCTAssertEqual(filter.pendingReports.count, 1)
    }

    func testCodexCommandFinishingLeavesAnotherCommandsDialogUp() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(codex(.working, at: 1, starts: true)))
        XCTAssertNotNil(filter.process(codex(.awaitingInput, tool: first, at: 2)))
        XCTAssertNotNil(filter.process(codex(.awaitingInput, tool: second, at: 3)))
        XCTAssertNil(filter.process(codex(.working, tool: first, at: 4)))
        XCTAssertEqual(filter.pendingReports.count, 1, "its own completion resolves only its own wait")
        XCTAssertEqual(filter.process(codex(.working, tool: second, at: 5))?.activity, .working)
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testCodexQuestionSurvivesAnUnrelatedToolEvent() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(codex(.working, at: 1, starts: true)))
        XCTAssertNotNil(filter.process(codex(.awaitingInput, call: question, at: 2)))
        XCTAssertNil(filter.process(codex(.working, tool: first, at: 3)))
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertEqual(filter.process(codex(.working, call: question, at: 4))?.activity, .working)
    }

    private func grok(_ activity: AgentActivity, call: String? = nil, role: String? = nil,
                      starts: Bool = false, at time: Double) -> AgentActivityReport {
        .init(agent: "grok", activity: activity, sessionID: "session", toolRequestID: role ?? first,
              isWorkStart: starts, toolCallID: call, capturedAt: time)
    }

    func testGrokToolStartedAfterTheWaitClearsItWhileEarlierToolsKeepRunning() {
        let early = String(repeating: "d", count: 64)
        let later = String(repeating: "e", count: 64)
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(grok(.working, call: early, starts: true, at: 1)))
        XCTAssertNotNil(filter.process(grok(.working, call: second, starts: true, at: 2)))
        XCTAssertNotNil(filter.process(grok(.awaitingInput, at: 3)))
        XCTAssertNil(filter.process(grok(.working, call: early, at: 4)), "a tool from before the dialog finishing proves nothing")
        XCTAssertEqual(filter.pendingReports.count, 1)
        XCTAssertEqual(filter.process(grok(.working, call: later, starts: true, at: 5))?.activity, .working)
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    private func agy(_ activity: AgentActivity, tool: String? = nil, snapshot: Bool = false,
                     starts: Bool = false, at time: Double) -> AgentActivityReport {
        .init(agent: "antigravity", activity: activity, sessionID: "session", toolRequestID: tool,
              isStatusSnapshot: snapshot, isWorkStart: starts, capturedAt: time)
    }

    func testAntigravityNextInvocationClearsAQuestionWhoseCompletionNeverArrived() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(agy(.working, starts: true, at: 1)))
        XCTAssertNotNil(filter.process(agy(.awaitingInput, tool: question, at: 2)))
        XCTAssertEqual(filter.process(agy(.working, starts: true, at: 3))?.activity, .working)
        XCTAssertTrue(filter.pendingReports.isEmpty)
    }

    func testAntigravityInvocationStartedBeforeThePermissionDoesNotClearIt() {
        var filter = AgentReportFilter()
        XCTAssertNotNil(filter.process(agy(.working, starts: true, at: 1)))
        XCTAssertNotNil(filter.process(agy(.awaitingInput, tool: first, snapshot: true, at: 5)))
        XCTAssertNil(filter.process(agy(.working, starts: true, at: 4)))
        XCTAssertEqual(filter.pendingReports.count, 1)
    }
}
