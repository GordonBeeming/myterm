import Foundation
import Testing
@testable import SwiftTerm

#if os(macOS)
/// Covers when a macOS TerminalView repaints: not while hidden, once when it
/// comes back, and one frame for any number of requests.
@MainActor
final class DisplaySchedulingTests {
    private func makeView() -> TerminalView {
        let view = TerminalView(frame: CGRect(origin: .zero, size: .init(width: 400, height: 100)))
        // Construction itself queues a repaint on the real timer; settle it so
        // each test starts with the gate open and the injected scheduler in charge.
        view.pendingDisplay = false
        view.disarmDisplayStallWatchdog()
        view.terminal.updateFullScreen()
        view.updateDisplay()
        return view
    }

    private func output(_ view: TerminalView, _ text: String) {
        view.feed(byteArray: Array(text.utf8)[...])
    }

    @Test func testAHiddenViewSchedulesNoFrameAndArmsNoWatchdog() {
        let view = makeView()
        var frames = 0
        view.displayFrameScheduler = { _ in frames += 1 }
        view.setDisplayVisible(false)

        output(view, "hello\r\n")
        view.queuePendingDisplay()

        #expect(frames == 0)
        #expect(!view.pendingDisplay)
        #expect(!view.displayStallArmed)
        #expect(view.displayOwedWhileHidden)
        // Parsing still ran, so the content is there to be painted later.
        #expect(view.terminal.getUpdateRange() != nil)
    }

    @Test func testHidingTheViewDisarmsAnArmedWatchdog() {
        let view = makeView()
        view.displayFrameScheduler = { _ in }
        view.queuePendingDisplay()
        #expect(view.displayStallArmed)
        #expect(view.pendingDisplay)

        view.setDisplayVisible(false)

        #expect(!view.displayStallArmed)
        // The requested frame will never be driven, so the gate must reopen.
        #expect(!view.pendingDisplay)
        #expect(view.displayOwedWhileHidden)
    }

    @Test func testBecomingVisibleRepaintsTheOwedFrameOnce() {
        let view = makeView()
        var frames = 0
        view.displayFrameScheduler = { _ in frames += 1 }
        view.setDisplayVisible(false)
        output(view, "while hidden\r\n")
        #expect(view.terminal.getUpdateRange() != nil)

        view.setDisplayVisible(true)

        #expect(view.terminal.getUpdateRange() == nil)
        #expect(!view.displayOwedWhileHidden)
        #expect(frames == 0)
    }

    @Test func testSynchronizedOutputEndingWhileHiddenOnlyMarksTheRepaintOwed() {
        let view = makeView()
        view.setDisplayVisible(false)
        let esc = "\u{1b}"
        view.terminal.feed(text: "\(esc)[?2026h")
        view.terminal.feed(text: "held\r\n")
        view.terminal.feed(text: "\(esc)[?2026l")

        #expect(!view.terminal.synchronizedOutputActive)
        #expect(view.displayOwedWhileHidden)
        #expect(view.terminal.getUpdateRange() != nil)

        view.setDisplayVisible(true)
        #expect(view.terminal.getUpdateRange() == nil)
    }

    @Test func testRepeatedRequestsShareOneFrame() {
        let view = makeView()
        var pendingFrames: [() -> Void] = []
        view.displayFrameScheduler = { pendingFrames.append($0) }

        for _ in 0..<5 {
            output(view, "line\r\n")
        }

        #expect(pendingFrames.count == 1)
        #expect(view.pendingDisplay)

        pendingFrames.removeFirst()()
        #expect(!view.pendingDisplay)
        #expect(view.terminal.getUpdateRange() == nil)

        output(view, "next\r\n")
        #expect(pendingFrames.count == 1)
    }

    @Test func testAFrameThatArrivesAfterTheViewWasHiddenDoesNotPaint() {
        let view = makeView()
        var pendingFrames: [() -> Void] = []
        view.displayFrameScheduler = { pendingFrames.append($0) }
        output(view, "queued\r\n")
        #expect(pendingFrames.count == 1)

        view.setDisplayVisible(false)
        pendingFrames.removeFirst()()

        #expect(view.terminal.getUpdateRange() != nil)
        #expect(view.displayOwedWhileHidden)
    }

    @Test func testMovingBetweenVisibleWindowsRequeuesTheOutstandingFrame() {
        let view = makeView()
        var frames = 0
        view.displayFrameScheduler = { _ in frames += 1 }
        output(view, "queued\r\n")
        #expect(frames == 1)
        // Stands in for the display link bound to the old window.
        view.displayLinkDriver = NSObject()

        view.resetDisplayLink()

        #expect(view.displayLinkDriver == nil)
        #expect(frames == 2)
        #expect(view.pendingDisplay)
    }

    @Test func testHidingDuringASynchronizedWindowKeepsTheDebtAndRearmsOnReveal() {
        let view = makeView()
        let esc = "\u{1b}"
        view.terminal.feed(text: "\(esc)[?2026h")
        // Output inside the window arms the watchdog without requesting a frame.
        output(view, "held\r\n")
        #expect(view.displayStallArmed)
        #expect(!view.pendingDisplay)

        view.setDisplayVisible(false)
        #expect(!view.displayStallArmed)
        #expect(view.displayOwedWhileHidden)

        view.setDisplayVisible(true)
        #expect(view.terminal.synchronizedOutputActive)
        #expect(view.displayStallArmed)
        view.terminal.feed(text: "\(esc)[?2026l")
    }

    @Test func testOutputArrivingDuringAFrameGetsItsOwnFrame() {
        let view = makeView()
        var frames: [() -> Void] = []
        view.displayFrameScheduler = { frames.append($0) }
        output(view, "one\r\n")
        #expect(frames.count == 1)

        // The frame has started (request consumed) when more output lands.
        view.consumeDisplayRequest()
        output(view, "two\r\n")

        #expect(frames.count == 2)
    }

    @Test func testAViewStartedHiddenPaintsNothingUntilItIsRevealed() {
        let view = makeView()
        var frames = 0
        view.displayFrameScheduler = { _ in frames += 1 }
        view.startDisplayHidden()

        output(view, "background\r\n")
        #expect(frames == 0)
        #expect(view.terminal.getUpdateRange() != nil)

        view.setDisplayVisible(true)
        #expect(view.terminal.getUpdateRange() == nil)
    }

    @Test func testMetalMayNotDrawWhileHiddenOrSynchronized() {
        let view = makeView()
        #expect(view.metalDrawAllowed)
        view.setDisplayVisible(false)
        #expect(!view.metalDrawAllowed)
        #expect(view.displayOwedWhileHidden)
        view.setDisplayVisible(true)
        view.terminal.feed(text: "\u{1b}[?2026h")
        #expect(!view.metalDrawAllowed)
        view.terminal.feed(text: "\u{1b}[?2026l")
    }

    @Test func testAStaleWatchdogTimerDoesNotClearTheOneThatReplacedIt() {
        let view = makeView()
        view.armDisplayStallWatchdog()
        let stale = view.displayStallGeneration
        view.disarmDisplayStallWatchdog()
        view.armDisplayStallWatchdog()
        #expect(view.displayStallGeneration != stale)

        view.fireDisplayStallWatchdog(generation: stale)

        #expect(view.displayStallArmed)
        view.disarmDisplayStallWatchdog()
    }

    @Test func testAFeedAfterRevealKeepsItsWatchdogWhenAHiddenFeedFinishesLate() {
        let view = makeView()
        view.terminal.feed(text: "\u{1b}[?2026h")
        view.setDisplayVisible(false)
        view.setDisplayVisible(true)
        #expect(view.displayStallArmed)

        // A visible view's check neither disarms nor records debt.
        #expect(!view.deferDisplayIfHidden())

        #expect(view.displayStallArmed)
        view.terminal.feed(text: "\u{1b}[?2026l")
    }

    @Test func testOutputRacingTheHideIsEitherPaintedOrOwedNeverLost() {
        let view = makeView()
        view.displayFrameScheduler = { _ in }
        output(view, "a\r\n")
        view.setDisplayVisible(false)
        // Whichever side of the hide the feed fell on, debt exists.
        #expect(view.displayOwedWhileHidden)
        #expect(!view.pendingDisplay)
        output(view, "b\r\n")
        #expect(view.displayOwedWhileHidden)
        #expect(!view.displayStallArmed)
    }

    @Test func testTakingTheUpdateRangeLeavesLaterRowsForTheNextFrame() {
        let view = makeView()
        view.terminal.feed(text: "first\r\n")
        let taken = view.terminal.takeUpdateRange()
        #expect(taken != nil)
        #expect(view.terminal.getUpdateRange() == nil)

        view.terminal.feed(text: "second\r\n")
        #expect(view.terminal.getUpdateRange() != nil)
    }

    @Test func testBackToBackSynchronizedUpdatesStillPresentEachCompletedFrame() {
        let view = makeView()
        let esc = "\u{1b}"
        for round in 0..<3 {
            view.terminal.feed(text: "\(esc)[?2026h")
            view.terminal.feed(text: "round \(round)\r\n")
            // The end marker paints and requests the Metal frame, and the same
            // feed opens the next update before MTKView gets to draw it. MTKView
            // cannot run here, so this drives the request and the draw gate
            // directly, which is where the frame used to be dropped.
            view.terminal.feed(text: "\(esc)[?2026l")
            view.requestMetalDisplay()
            view.terminal.feed(text: "\(esc)[?2026h")
            #expect(view.terminal.synchronizedOutputActive)

            // Checking eligibility does not consume the frame, so a draw that
            // fails to get a drawable can be retried.
            #expect(view.metalDrawAllowed)
            #expect(view.metalDrawAllowed)
            // Submitting it delivers it: later draws wait for the next end marker.
            view.metalFrameSubmitted()
            #expect(!view.metalDrawAllowed)
            view.terminal.feed(text: "\(esc)[?2026l")
        }
    }

    @Test func testRowsDirtiedWhileTheRangeIsTakenAreNeverErased() {
        let view = makeView()
        guard let terminal = view.terminal else {
            Issue.record("view has no terminal")
            return
        }
        let rows = terminal.rows
        // Each writer pass dirties exactly one row, so a take that erased a row
        // dirtied after it read the range would leave that row uncovered.
        let writer = Thread {
            for i in 0..<20_000 { terminal.updateRange(i % rows) }
        }
        writer.start()
        var covered = Set<Int>()
        func collect() {
            guard let range = terminal.takeUpdateRange() else { return }
            for y in range.startY...min(range.endY, rows - 1) { covered.insert(y) }
        }
        while !writer.isFinished { collect() }
        collect()
        #expect(covered == Set(0..<rows))
    }

    @Test func testAFailedMetalDrawKeepsTheCompletedFrameForTheRetry() {
        let view = makeView()
        let esc = "\u{1b}"
        view.terminal.feed(text: "\(esc)[?2026h")
        view.terminal.feed(text: "x")
        view.terminal.feed(text: "\(esc)[?2026l")
        view.requestMetalDisplay()
        view.terminal.feed(text: "\(esc)[?2026h")

        // A draw that passes the gate but cannot acquire a drawable or encoder
        // never reaches metalFrameSubmitted, and the cursor blink check only
        // asks; neither may use the frame up.
        #expect(view.metalDrawAllowed)
        #expect(view.metalCompletedFramePending)
        #expect(view.metalDrawAllowed)

        view.metalFrameSubmitted()
        #expect(!view.metalCompletedFramePending)
        #expect(!view.metalDrawAllowed)
        view.terminal.feed(text: "\(esc)[?2026l")
    }
}
#endif
