import Darwin
import Foundation
import MyTermCore
import XCTest

@testable import MyTerm

/// Payloads captured from the agents' own hooks, run through the shipped hook script and the
/// report filter in the order the agent sent them.
///
/// Fixtures live in `Tests/Fixtures/agent-hooks/<agent>/`. Each records whether it was captured
/// from a live session or written from the documented schema, because a fixture that was never
/// observed can only prove the code handles the shape, not that the agent sends it.
@MainActor
final class AgentHookFixtureReplayTests: XCTestCase {
    private struct Step {
        let report: AgentActivityReport?
        let pending: Int
    }

    private var directory: URL!
    private var output: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-hook-replay-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory.appending(path: "bin"), withIntermediateDirectories: true)
        output = directory.appending(path: "tty1", directoryHint: .notDirectory)
        let relative = "../" + output.path.drop(while: { $0 == "/" })
        let script = """
        #!/bin/sh
        if [ "$2" = 'tty=' ]; then echo '\(relative)'; exit 0; fi
        echo '1 ttys999 /usr/local/bin/claude'
        """
        let ps = directory.appending(path: "bin/ps")
        try script.write(to: ps, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ps.path)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func fixture(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: repositoryRoot.appending(path: "Tests/Fixtures/agent-hooks/\(path).json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func monotonicNow() -> Double {
        var instant = timespec()
        clock_gettime(CLOCK_MONOTONIC, &instant)
        return Double(instant.tv_sec) + Double(instant.tv_nsec) / 1e9
    }

    private func runHook(args: [String], payload: [String: Any]) throws -> AgentActivityReport? {
        try? FileManager.default.removeItem(at: output)
        let resources = repositoryRoot.appending(path: "Resources")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [resources.appending(path: "myterm-agent-hook").path] + args
        var environment = [
            "MYTERM_PANE_ID": "pane",
            "MYTERM_RESOURCE_DIR": resources.path,
            "PATH": directory.appending(path: "bin").path + ":/usr/bin:/bin",
        ]
        if args.last == "status" { environment["MYTERM_AGENT_CAPTURE_TIME"] = String(format: "%.9f", monotonicNow()) }
        process.environment = environment
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "the hook must never fail the agent")
        guard let written = try? String(contentsOf: output, encoding: .utf8),
              let start = written.range(of: "\u{1B}]7337;"),
              let end = written.range(of: "\u{1B}\\", range: start.upperBound..<written.endIndex) else { return nil }
        return AgentActivityMarker.report(fromPayload: String(written[start.upperBound..<end.lowerBound]))
    }

    /// Replays the events in order. `report` is what the filter lets through.
    private func replay(_ path: String) throws -> [Step] {
        let events = try XCTUnwrap(try fixture(path)["events"] as? [[String: Any]])
        var filter = AgentReportFilter()
        return try events.map { event in
            let args = try XCTUnwrap(event["hookArgs"] as? [String])
            let payload = try XCTUnwrap(event["payload"] as? [String: Any])
            let incoming = try runHook(args: args, payload: payload)
            let emitted = incoming.flatMap { filter.process($0) }
            return Step(report: emitted, pending: filter.pendingReports.count)
        }
    }

    private func activities(_ steps: [Step]) -> [String] {
        steps.map { $0.report.map { "\($0.activity)" } ?? "-" }
    }

    func testFixturesStateWhereTheyCameFrom() throws {
        for path in ["codex/approved-command", "codex/denied-by-hook-then-next-tool", "codex/declined-with-interrupt",
                     "codex/parallel-permissions", "codex/question-async", "antigravity/question-skipped",
                     "antigravity/tool-run-tui", "grok/parallel-tools-then-new-tool", "grok/denied-permission", "grok/question"] {
            let source = try XCTUnwrap(try fixture(path)["source"] as? String, path)
            XCTAssertFalse(source.isEmpty, path)
        }
    }

    func testCodexApprovedLongCommandClearsWhenItsToolEventArrives() throws {
        let steps = try replay("codex/approved-command")
        XCTAssertEqual(activities(steps), ["ready", "working", "awaitingInput", "working", "finished"])
        XCTAssertEqual(steps.map(\.pending), [0, 0, 1, 0, 0])
    }

    func testCodexPermissionDeniedByAHookStaysWaitingUntilTheTurnEnds() throws {
        // Known limit: Codex sends no tool starts, so a different command finishing cannot be told
        // apart from an already-running one finishing while the dialog is open. A "No" answer
        // fires Interrupt instead and is covered below.
        let steps = try replay("codex/denied-by-hook-then-next-tool")
        XCTAssertEqual(activities(steps), ["ready", "working", "awaitingInput", "-", "finished"])
        XCTAssertEqual(steps.map(\.pending), [0, 0, 1, 1, 0])
    }

    func testCodexDecliningTheDialogReturnsThePaneToReady() throws {
        let steps = try replay("codex/declined-with-interrupt")
        XCTAssertEqual(activities(steps), ["ready", "working", "working", "awaitingInput", "ready"])
        XCTAssertEqual(steps.last?.pending, 0)
    }

    func testCodexParallelPermissionsStayWaitingUntilEachOwnCommandFinishes() throws {
        let steps = try replay("codex/parallel-permissions")
        XCTAssertEqual(activities(steps), ["ready", "working", "awaitingInput", "awaitingInput", "-", "working", "finished", "exited"])
        XCTAssertEqual(steps.map(\.pending), [0, 0, 1, 2, 1, 0, 0, 0])
    }

    func testCodexAsynchronousQuestionNeverRaisesAWait() throws {
        let steps = try replay("codex/question-async")
        XCTAssertEqual(activities(steps), ["ready", "working", "-"])
        XCTAssertEqual(steps.last?.pending, 0)
    }

    func testAntigravityQuestionClearsOnItsToolCompletionAndTheNextInvocationIsOnlyWork() throws {
        let steps = try replay("antigravity/question-skipped")
        XCTAssertEqual(activities(steps), ["ready", "working", "awaitingInput", "working", "working", "finished"])
        XCTAssertEqual(steps.map(\.pending), [0, 0, 1, 0, 0, 0])
        XCTAssertFalse(try XCTUnwrap(steps[3].report).isWorkStart,
                       "the question's completion resolves the wait; only the next invocation hook starts work")
        XCTAssertTrue(try XCTUnwrap(steps[4].report).isWorkStart)
    }

    func testAntigravityToolHookCarryingAnInvocationNumberIsNotAWorkStart() throws {
        let events = try XCTUnwrap(try fixture("antigravity/question-skipped")["events"] as? [[String: Any]])
        var completion = try XCTUnwrap(events[3]["payload"] as? [String: Any])
        completion["invocationNum"] = 1
        let report = try XCTUnwrap(try runHook(args: ["antigravity", "working"], payload: completion))
        XCTAssertFalse(report.isWorkStart)
        XCTAssertNotNil(report.toolRequestID)
    }

    func testAntigravityInteractiveRunWithoutHookVisibleToolsReportsReadyWorkingFinished() throws {
        let steps = try replay("antigravity/tool-run-tui")
        XCTAssertEqual(activities(steps), ["ready", "working", "finished"])
        XCTAssertEqual(steps.map(\.pending), [0, 0, 0])
    }

    func testAntigravityStatusSnapshotsMapTheirAgentState() throws {
        let snapshots = try XCTUnwrap(try fixture("antigravity/tool-run-tui")["statusSnapshots"] as? [[String: Any]])
        XCTAssertFalse(snapshots.isEmpty)
        for snapshot in snapshots {
            let payload = try XCTUnwrap(snapshot["payload"] as? [String: Any])
            let report = try XCTUnwrap(try runHook(args: ["antigravity", "status"], payload: payload))
            XCTAssertTrue(report.isStatusSnapshot)
            switch payload["agent_state"] as? String {
            case "working": XCTAssertEqual(report.activity, .working)
            case "idle": XCTAssertTrue([.finished, .ready].contains(report.activity))
            default: XCTFail("unexpected state in the fixture: \(String(describing: payload["agent_state"]))")
            }
        }
    }

    func testGrokPermissionWaitClearsWhenAToolStartsAfterItWhileEarlierToolsAreStillRunning() throws {
        let steps = try replay("grok/parallel-tools-then-new-tool")
        // Tool a finishing cannot show the dialog closed: b started before the wait and is still running.
        XCTAssertEqual(steps[5].pending, 1, "an earlier tool finishing leaves the wait up")
        XCTAssertEqual(steps[6].pending, 0, "a tool that starts after the wait means the agent moved on")
        XCTAssertEqual(steps[6].report?.activity, .working)
        XCTAssertEqual(steps.last?.report?.activity, .finished)
    }

    func testGrokDeniedPermissionClearsWhenTheDeniedToolSettles() throws {
        let steps = try replay("grok/denied-permission")
        XCTAssertEqual(steps[3].report?.activity, .awaitingInput)
        XCTAssertEqual(steps[4].pending, 0)
        XCTAssertEqual(steps[4].report?.activity, .working)
    }

    func testGrokQuestionClearsWhenTheQuestionToolCompletes() throws {
        let steps = try replay("grok/question")
        XCTAssertEqual(steps[3].report?.activity, .awaitingInput)
        XCTAssertEqual(steps[3].pending, 1)
        XCTAssertEqual(steps[4].pending, 0)
        XCTAssertEqual(steps[4].report?.activity, .working)
    }
}
