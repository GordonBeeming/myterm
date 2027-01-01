import XCTest
@testable import MyTermCompanion

final class TerminalInputDoubtTests: XCTestCase {
    private let start = ContinuousClock.now

    /// Attached to shell 100, with a command sent that nothing has answered.
    private func unanswered() -> TerminalInputDoubt {
        var doubt = TerminalInputDoubt()
        XCTAssertFalse(doubt.attached(shellPID: 100, at: start))
        doubt.willSend()
        doubt.didSend()
        doubt.dropped(at: start)
        return doubt
    }

    func testAReplacedShellWarnsHoweverQuickTheReattachWas() {
        var doubt = unanswered()

        XCTAssertTrue(doubt.attached(shellPID: 200, at: start + .milliseconds(10)))
    }

    func testTheSameShellWarnsAfterFiveSeconds() {
        var doubt = unanswered()
        // A retry that fails again does not restart the clock.
        doubt.dropped(at: start + .seconds(4))

        XCTAssertTrue(doubt.attached(shellPID: 100, at: start + .seconds(5)))
    }

    func testTheSameShellSaysNothingAfterAShorterGap() {
        var doubt = unanswered()

        XCTAssertFalse(doubt.attached(shellPID: 100, at: start + .milliseconds(4_999)))
    }

    func testNothingUnacknowledgedNeverWarns() {
        var answered = TerminalInputDoubt()
        XCTAssertFalse(answered.attached(shellPID: 100, at: start))
        answered.willSend()
        answered.didSend()
        answered.outputArrived()
        answered.dropped(at: start)
        XCTAssertFalse(answered.attached(shellPID: 200, at: start + .seconds(60)))

        var idle = TerminalInputDoubt()
        XCTAssertFalse(idle.attached(shellPID: 100, at: start))
        idle.dropped(at: start)
        XCTAssertFalse(idle.attached(shellPID: 200, at: start + .seconds(60)))
    }

    func testOutputDuringASendDoesNotConfirmIt() {
        var doubt = TerminalInputDoubt()
        XCTAssertFalse(doubt.attached(shellPID: 100, at: start))
        doubt.willSend()
        doubt.outputArrived()
        doubt.dropped(at: start)
        doubt.didSend()

        XCTAssertTrue(doubt.attached(shellPID: 100, at: start + .seconds(6)))
    }

    func testOneOutageWarnsOnce() {
        var doubt = unanswered()
        XCTAssertTrue(doubt.attached(shellPID: 200, at: start))
        doubt.dropped(at: start)

        XCTAssertFalse(doubt.attached(shellPID: 300, at: start + .seconds(9)))
    }
}
