#if os(macOS) && canImport(MetalKit)
import AppKit
import MetalKit
@testable import SwiftTerm
import XCTest

/// AppKit moves keyboard focus only to the view a click hits, and only when that view accepts
/// first responder. A pane that renders through Metal is covered by its Metal view, so a click
/// there must still land on the terminal or keys keep going to the previously focused pane.
@MainActor
final class TerminalMetalClickFocusTests: XCTestCase {
    func testAClickOverTheMetalViewHitsTheTerminal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("This Mac has no Metal device, so no pane renders through Metal.")
        }
        let frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let container = NSView(frame: frame)
        let terminal = TerminalView(frame: frame)
        container.addSubview(terminal)
        terminal.addSubview(terminal.makeMetalView(frame: terminal.bounds, device: device))

        let hit = container.hitTest(NSPoint(x: 100, y: 100))

        XCTAssertTrue(hit === terminal)
        XCTAssertEqual(hit?.acceptsFirstResponder, true)
    }
}
#endif
