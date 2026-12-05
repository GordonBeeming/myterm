import Foundation
import XCTest
@testable import MyTermCore

final class ProgramStatusReportTests: XCTestCase {
    private func base64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }

    func testProbeIsRecognisedAndIsNotAReport() {
        XCTAssertTrue(ProgramStatusReport.isProbe("?"))
        XCTAssertNil(ProgramStatusReport(payload: "?"))
    }

    func testProbeReplyIsAnOSC7501ReplyThatStartsWithAQuestionMark() {
        XCTAssertTrue(ProgramStatusReport.probeReply.hasPrefix("\u{1B}]7501;?"))
        XCTAssertTrue(ProgramStatusReport.probeReply.hasSuffix("\u{1B}\\"))
    }

    func testWorkingReportDecodesEveryField() throws {
        let payload = "state=working:app=claude-code:progress=140:title=\(base64("Fix login")):msg=\(base64("Reading the auth module"))"
        let report = try XCTUnwrap(ProgramStatusReport(payload: payload))
        XCTAssertEqual(report.state, .working)
        XCTAssertEqual(report.app, "claude-code")
        XCTAssertEqual(report.progress, 100, "progress is clamped to a percentage")
        XCTAssertEqual(report.title, "Fix login")
        XCTAssertEqual(report.message, "Reading the auth module")
        XCTAssertFalse(report.isChild)
    }

    func testBlockedReportKeepsItsKind() throws {
        let report = try XCTUnwrap(ProgramStatusReport(payload: "state=blocked:app=claude-code:kind=permission"))
        XCTAssertEqual(report.state, .blocked)
        XCTAssertEqual(report.kind, "permission")
    }

    func testClearReportsForTheProgramAndForAChild() throws {
        XCTAssertEqual(ProgramStatusReport(payload: "state=clear")?.state, .clear)
        let child = try XCTUnwrap(ProgramStatusReport(payload: "state=clear:id=task-1"))
        XCTAssertTrue(child.isChild)
    }

    func testDamagedReportsAreIgnored() {
        XCTAssertNil(ProgramStatusReport(payload: ""))
        XCTAssertNil(ProgramStatusReport(payload: "state=sleeping:app=x"))
        XCTAssertNil(ProgramStatusReport(payload: "app=claude-code"))
        XCTAssertNil(ProgramStatusReport(payload: "state=working:" + String(repeating: "x", count: 9000)))
        XCTAssertNil(ProgramStatusReport(payload: "state=working:msg=%%%")?.message, "bad base64 has no text")
    }

    func testMessageCannotCarryControlCharactersOrNewlines() throws {
        let report = try XCTUnwrap(ProgramStatusReport(payload: "state=working:msg=\(base64("line one\n\u{1B}[31mtwo\t"))"))
        XCTAssertEqual(report.message, "line one  [31mtwo")
    }

    func testStatusLineFollowsTheProgramAndIgnoresChildren() {
        let working = ProgramStatusReport(state: .working, message: "Running tests")
        XCTAssertEqual(working.statusLine(replacing: nil), "Running tests")
        let child = ProgramStatusReport(state: .working, id: "agent-2", message: "Subagent work")
        XCTAssertEqual(child.statusLine(replacing: "Running tests"), "Running tests")
        XCTAssertNil(ProgramStatusReport(state: .idle).statusLine(replacing: "Running tests"))
        XCTAssertNil(ProgramStatusReport(state: .clear).statusLine(replacing: "Running tests"))
        XCTAssertEqual(ProgramStatusReport(state: .done, message: "Tests pass").statusLine(replacing: "x"), "Tests pass")
    }

    private func claude(_ state: ProgramStatusReport.State, id: String? = nil) -> ProgramStatusReport {
        ProgramStatusReport(state: state, app: "claude-code", id: id)
    }

    func testPermissionPromptAndItsAnswerCorrectTheHooks() {
        XCTAssertEqual(claude(.blocked).correctedActivity(after: .working), .awaitingInput)
        XCTAssertEqual(claude(.working).correctedActivity(after: .awaitingInput), .working,
                       "an answered prompt goes back to working before the turn ends")
    }

    func testInterruptedTurnStopsLookingBusy() {
        XCTAssertEqual(claude(.idle).correctedActivity(after: .working), .ready)
        XCTAssertEqual(claude(.idle).correctedActivity(after: .awaitingInput), .ready)
    }

    func testFinishedOnlyAfterWork() {
        XCTAssertEqual(claude(.done).correctedActivity(after: .working), .finished)
        XCTAssertEqual(claude(.error).correctedActivity(after: .awaitingInput), .finished)
        XCTAssertNil(claude(.done).correctedActivity(after: nil), "a resumed conversation is not newly finished")
        XCTAssertNil(claude(.done).correctedActivity(after: .ready))
        XCTAssertNil(claude(.idle).correctedActivity(after: nil), "startup has nothing to correct")
    }

    func testAgreementWithTheHooksChangesNothing() {
        XCTAssertNil(claude(.working).correctedActivity(after: .working))
        XCTAssertNil(claude(.blocked).correctedActivity(after: .awaitingInput))
        XCTAssertNil(claude(.done).correctedActivity(after: .finished))
    }

    func testChildrenClearAndUnknownProgramsNeverCorrect() {
        XCTAssertNil(claude(.blocked, id: "task-1").correctedActivity(after: .working))
        XCTAssertNil(claude(.clear).correctedActivity(after: .working), "hooks and the shell report an exit")
        XCTAssertNil(ProgramStatusReport(state: .blocked, app: "other-tool").correctedActivity(after: .working))
        XCTAssertNil(ProgramStatusReport(state: .blocked).correctedActivity(after: .working))
    }
}
