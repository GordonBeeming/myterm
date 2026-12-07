#if os(macOS)
import AppKit
@testable import SwiftTerm
import SwiftUI
import XCTest

/// MyTerm hosts every terminal inside one SwiftUI window. Anything the terminal does that makes
/// the hosting view need layout costs a render of the whole window: sidebar, tabs, every pane.
@MainActor
final class TerminalHostLayoutTests: XCTestCase {
    private final class CountingHostingView: NSHostingView<TerminalHost> {
        var layouts = 0
        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    struct TerminalHost: NSViewRepresentable {
        let terminal: TerminalView
        func makeNSView(context: Context) -> TerminalView { terminal }
        func updateNSView(_ nsView: TerminalView, context: Context) {}
    }

    /// One redraw the way Claude Code and other TUIs emit it: hide the cursor, repaint a few
    /// rows, put the cursor back in the input box and show it again.
    private static func redraw(_ index: Int) -> [UInt8] {
        let rows = (0..<4).map { "\u{1b}[\($0 + 2);1H\u{1b}[2K⏺ streaming line \(index)-\($0)" }.joined()
        return Array("\u{1b}[?2026h\u{1b}[?25l\(rows)\u{1b}[20;3H> \u{1b}[?25h\u{1b}[?2026l".utf8)
    }

    func testStreamingRedrawsDoNotLayOutTheHostingWindow() throws {
        let terminal = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 500))
        let host = CountingHostingView(rootView: TerminalHost(terminal: terminal))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // The window is never on screen, so the view would defer every repaint as hidden. Mark it
        // visible, and run any scheduled display frame by hand, so each redraw reaches
        // updateDisplay and the caret placement in it the way it does on screen. Closing a
        // synchronized-output window paints straight away rather than through a frame.
        var pendingFrames: [() -> Void] = []
        terminal.displayFrameScheduler = { pendingFrames.append($0) }
        func drawPendingFrames() {
            while !pendingFrames.isEmpty { pendingFrames.removeFirst()() }
        }
        // SwiftUI puts the terminal in the window during this first layout, and moving to an
        // off-screen window marks it hidden, so it is made visible after that.
        window.layoutIfNeeded()
        terminal.setDisplayVisible(true)
        terminal.feed(byteArray: Self.redraw(-1)[...])
        drawPendingFrames()
        window.layoutIfNeeded()

        let before = host.layouts
        var caretsPlaced = 0
        var framesNeedingLayout = 0
        for index in 0..<50 {
            terminal.feed(byteArray: Self.redraw(index)[...])
            drawPendingFrames()
            // Each redraw leaves the cursor shown on the prompt line, after "> " at column 3.
            let caret = try XCTUnwrap(terminal.caretView)
            let expectedX = terminal.cellDimension.width * 4
            if caret.superview === terminal, !caret.isHidden, abs(caret.frame.origin.x - expectedX) < 0.5 {
                caretsPlaced += 1
            }
            if host.needsLayout || terminal.needsLayout { framesNeedingLayout += 1 }
            window.layoutIfNeeded()
        }

        XCTAssertEqual(caretsPlaced, 50, "every redraw should show the caret at the prompt")
        XCTAssertEqual(framesNeedingLayout, 0, "redraws that invalidated the host's layout")
        XCTAssertEqual(host.layouts - before, 0, "hosting view layout passes caused by streaming output")
    }
}
#endif
