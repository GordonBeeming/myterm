#if os(macOS)
import AppKit
import SwiftTerm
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
        window.layoutIfNeeded()
        terminal.feed(byteArray: Self.redraw(-1)[...])
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        window.layoutIfNeeded()

        let before = host.layouts
        var framesNeedingLayout = 0
        for index in 0..<50 {
            terminal.feed(byteArray: Self.redraw(index)[...])
            if host.needsLayout || terminal.needsLayout { framesNeedingLayout += 1 }
            window.layoutIfNeeded()
        }

        XCTAssertEqual(framesNeedingLayout, 0, "redraws that invalidated the host's layout")
        XCTAssertEqual(host.layouts - before, 0, "hosting view layout passes caused by streaming output")
    }
}
#endif
