import Foundation
import MyTermCore
import XCTest
@testable import MyTerm

final class RestartReportTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func agent(_ name: String, _ identity: AgentIdentity = .claude, problem: RestartResumeProblem? = nil,
                       activity: ServerRestartActivity? = nil) -> RestartExpectedAgent {
        RestartExpectedAgent(tab: tab(name), agent: identity, problem: problem, activity: activity,
                             activitySince: activity == nil ? nil : start.addingTimeInterval(-60))
    }

    private func tab(_ name: String) -> RestartTabRef {
        RestartTabRef(workspaceID: WorkspaceID(rawValue: UUID()), tabID: TabID(rawValue: UUID()),
                      workspaceName: "api", tabName: name, serverSession: UUID())
    }

    private func resume(_ agent: RestartExpectedAgent, _ state: ServerRestartResumeState,
                        _ reason: ServerRestartFailureReason? = nil) throws -> ServerRestartResume {
        ServerRestartResume(session: try XCTUnwrap(agent.tab.serverSession), state: state, reason: reason)
    }

    private func resuming(_ agents: [RestartExpectedAgent]) -> RestartReport {
        var report = RestartReport(inventory: RestartInventory(agents: agents), now: start)
        report.beginRestarting(at: start)
        report.beginResuming(at: start)
        return report
    }

    func testTwentyTwoOfTwentyThreeWithACodexSessionThatWasNeverSaved() throws {
        let present = (1...22).map { agent("tab \($0)") }
        let missing = agent("sinkhole", .codex, problem: .noSavedSession)
        var report = resuming(present + [missing])
        report.recordResumes(try present.map { try resume($0, .back) }, live: [], now: start)

        XCTAssertTrue(report.isFinished)
        XCTAssertEqual(report.headline, "22 of 23 agents are back")
        XCTAssertEqual(report.problemCount, 1)
        let first = try XCTUnwrap(report.resumeRows.first)
        XCTAssertEqual(first.tab.tabName, "sinkhole", "problems sort to the top")
        XCTAssertEqual(first.state, .problem(.noSavedSession))
        XCTAssertEqual(RestartRowText(first).sentence,
                       "api, sinkhole, Codex · No saved session, so it opened as a plain shell. Not resumed.")
    }

    func testEveryAgentBack() throws {
        let agents = [agent("one"), agent("two")]
        var report = resuming(agents)
        XCTAssertEqual(report.headline, "0 of 2 agents back")
        XCTAssertFalse(report.isFinished)
        report.recordResumes([try resume(agents[0], .back)], live: [agents[1].tab.tabID], now: start)
        XCTAssertEqual(report.headline, "All 2 agents are back")
        XCTAssertTrue(report.needsFollowing, "an agent can still fail just after it reports")
        report.recordResumes(nil, live: [], now: start.addingTimeInterval(RestartReport.settleWindow))
        XCTAssertFalse(report.needsFollowing)
    }

    func testAnAgentBackWithoutItsApprovalsSettingStillCountsAndSaysSo() throws {
        let agents = [agent("one"), agent("two"), agent("three")]
        var report = resuming(agents)
        let session = try XCTUnwrap(agents[1].tab.serverSession)
        func record(_ state: ServerRestartResumeState) throws {
            report.recordResumes([
                try resume(agents[0], .back),
                ServerRestartResume(session: session, state: state, notKept: ["aCodeFromLater", "permissionMode"]),
                ServerRestartResume(session: try XCTUnwrap(agents[2].tab.serverSession), state: .back,
                                    notKept: ["aCodeFromLater"]),
            ], live: [], now: start)
        }
        try record(.resuming)
        XCTAssertEqual(report.resumeRows.first?.losses, [], "it isn't back yet")

        try record(.back)
        XCTAssertEqual(report.headline, "All 3 agents are back")
        XCTAssertEqual(report.problemCount, 0)
        XCTAssertTrue(report.isFinished)
        XCTAssertEqual(report.resumeRows.map(\.needsSaying), [true, false, false])
        let row = try XCTUnwrap(report.resumeRows.first)
        XCTAssertEqual(row.tab.tabName, "two")
        XCTAssertEqual(RestartRowText(row).word, "Back")
        XCTAssertEqual(RestartRowText(row).sentence,
                       "api, two, Claude Code · Came back asking for approvals again. Back.")
        XCTAssertEqual(Set(ServerRestartLoss.allCases.map(\.sentence)).count, 3)
    }

    func testAnAgentThatReportsAndThenFailsIsNoLongerBack() throws {
        let one = agent("one")
        var report = resuming([one])
        report.recordResumes([try resume(one, .back)], live: [one.tab.tabID], now: start)
        XCTAssertEqual(report.backCount, 1)
        report.recordResumes([try resume(one, .resuming)], live: [one.tab.tabID], now: start.addingTimeInterval(5))
        XCTAssertEqual(report.resumeRows.first?.state, .resuming)
        XCTAssertFalse(report.isFinished)
        report.recordResumes([try resume(one, .failed, .agentFailed)], live: [], now: start.addingTimeInterval(20))
        XCTAssertEqual(report.resumeRows.first?.state, .problem(.resumeFailed(.agentFailed)))
        XCTAssertEqual(report.headline, "The agent didn’t come back")
    }

    func testAnAgentThatCouldNotBeEndedSaysWhyItWasNotStartedAgain() throws {
        let one = agent("one")
        var report = resuming([one])
        let session = try XCTUnwrap(one.tab.serverSession)
        let reply = Data(#"{"session":"\#(session.uuidString)","state":"failed","reason":"stillRunning"}"#.utf8)
        report.recordResumes([try JSONDecoder().decode(ServerRestartResume.self, from: reply)], live: [], now: start)
        XCTAssertEqual(report.resumeRows.first?.state, .problem(.resumeFailed(.stillRunning)))
    }

    func testAReportCountsFromWhenTheOldShellsMayHaveStopped() {
        var report = RestartReport(inventory: RestartInventory(agents: [agent("one")]), now: start)
        report.shellsMayStop(at: start)
        report.recordWaiting(blockingCount: 1, blockers: nil, now: start.addingTimeInterval(1))
        XCTAssertNil(report.evidenceSince, "the old server answered, so nothing had stopped")
        report.shellsMayStop(at: start.addingTimeInterval(2))
        report.beginRestarting(at: start.addingTimeInterval(3))
        report.beginResuming(at: start.addingTimeInterval(9))
        XCTAssertEqual(report.evidenceSince, start.addingTimeInterval(2))
        XCTAssertEqual(report.resumingSince, start.addingTimeInterval(9), "the timeout still starts at the reconnect")
    }

    func testFailuresWaitingForTheNetworkAndATimeoutThatALateSuccessOverturns() throws {
        let agents = [agent("one"), agent("two"), agent("three")]
        var report = resuming(agents)
        report.recordResumes([
            try resume(agents[0], .failed, .folderMissing),
            try resume(agents[1], .waitingForNetwork),
        ], live: [], now: start.addingTimeInterval(1))
        XCTAssertEqual(report.resumeRows.map(\.state),
                       [.problem(.resumeFailed(.folderMissing)), .waitingForNetwork, .waiting])

        report.recordResumes(nil, live: [], now: start.addingTimeInterval(RestartReport.resumeTimeout))
        XCTAssertTrue(report.isFinished)
        XCTAssertEqual(report.headline, "0 of 3 agents are back")
        XCTAssertEqual(report.resumeRows.filter { $0.state == .problem(.timedOut) }.count, 2)
        XCTAssertTrue(report.needsFollowing)

        report.recordResumes([try resume(agents[1], .back)], live: [],
                             now: start.addingTimeInterval(RestartReport.resumeTimeout + 30))
        XCTAssertEqual(report.backCount, 1)
    }

    func testARetryIsNotFailedAgainByTheAnswerItReplaces() throws {
        let agents = [agent("one")]
        var report = resuming(agents)
        let failure = try resume(agents[0], .failed, .launchFailed)
        report.recordResumes([failure], live: [], now: start)
        report.retry(agents[0].tab.tabID, at: start.addingTimeInterval(20))
        report.recordResumes([failure], live: [], now: start.addingTimeInterval(21))
        XCTAssertEqual(report.resumeRows.first?.state, .resuming)
        XCTAssertEqual(report.resumeRows.first?.isRetrying, true)
        report.recordResumes([failure], live: [], now: start.addingTimeInterval(40))
        XCTAssertEqual(report.resumeRows.first?.state, .problem(.resumeFailed(.launchFailed)))
    }

    func testBlockersAreNamedAndTheRestAreCounted() throws {
        let stuck = agent("sandbox"), busy = agent("checkout")
        var report = RestartReport(inventory: RestartInventory(agents: [stuck, busy],
                                                               connecting: [tab("logs")]), now: start)
        report.recordWaiting(blockingCount: 3, blockers: [
            ServerRestartAgent(session: try XCTUnwrap(stuck.tab.serverSession), activity: .working,
                               forSeconds: 90_000, quietSeconds: 259_200, resumable: true),
            ServerRestartAgent(session: try XCTUnwrap(busy.tab.serverSession), activity: .working,
                               forSeconds: 240, quietSeconds: RestartReport.stuckAfterSeconds - 1, resumable: true),
        ], now: start)

        XCTAssertEqual(report.headline, "Waiting for 3 agents to finish")
        XCTAssertEqual(report.blockerRows.map(\.state), [.stuck, .working])
        XCTAssertEqual(report.unidentifiedBlockers, 1)
        XCTAssertEqual(report.connectingRows.map(\.state), [.connecting])
        XCTAssertEqual(RestartRowText(report.blockerRows[0]).detail, "Claude Code · No activity for 3 days")
    }

    func testAnOlderServerWaitsOnTheAppsOwnView() {
        var report = RestartReport(inventory: RestartInventory(agents: [
            agent("one", activity: .awaitingInput), agent("two"),
        ]), now: start)
        report.recordWaiting(blockingCount: 2, blockers: nil, now: start)
        XCTAssertEqual(report.blockerRows.map(\.state), [.awaitingInput])
        XCTAssertEqual(report.blockerRows.first?.duration, 60)
        XCTAssertEqual(report.unidentifiedBlockers, 1)
    }

    func testTheExpectedListIsDeduplicatedAndFrozenOnceShellsStop() {
        let one = agent("one")
        var report = RestartReport(inventory: RestartInventory(agents: [one, one], connecting: [one.tab]), now: start)
        XCTAssertEqual(report.total, 1)
        XCTAssertTrue(report.connectingRows.isEmpty)
        report.beginRestarting(at: start)
        report.refresh(RestartInventory())
        XCTAssertEqual(report.total, 1)
    }
}
