import AppKit
@testable import SwiftTerm
import XCTest

/// Reverse video (SGR 7) with default colors, while default-background cells are drawn clear.
@MainActor
final class SwiftTermReverseVideoTests: XCTestCase {
    private let lightText = NSColor(srgbRed: 0.11, green: 0.11, blue: 0.12, alpha: 1)

    private func makeView() -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        view.nativeForegroundColor = lightText
        view.nativeBackgroundColor = .clear
        return view
    }

    private func colors(_ view: TerminalView, _ attribute: Attribute) throws -> (NSColor, NSColor) {
        let attributes = try XCTUnwrap(view.getAttributes(attribute, withUrl: false))
        return (try XCTUnwrap(attributes[.foregroundColor] as? NSColor),
                try XCTUnwrap(attributes[.backgroundColor] as? NSColor))
    }

    func testReversedDefaultTextUsesTheBackdropOnTheTextColor() throws {
        let view = makeView()
        view.inverseDefaultBackgroundColor = .white
        let (text, cell) = try colors(view, Attribute(fg: .defaultColor, bg: .defaultColor, style: .inverse))
        XCTAssertEqual(text, .white)
        XCTAssertEqual(cell, lightText, "The reversed cell is opaque, so the text stays readable")
    }

    func testReversedTextInReverseScreenModeIsReadable() throws {
        // DECSCNM (ESC [ ? 5 h) writes with .defaultInvertedColor in both channels.
        let view = makeView()
        view.inverseDefaultBackgroundColor = .white
        let attribute = Attribute(fg: .defaultInvertedColor, bg: .defaultInvertedColor, style: .inverse)
        let (text, cell) = try colors(view, attribute)
        XCTAssertEqual(text, .white)
        XCTAssertEqual(cell, lightText)
    }

    func testOrdinaryCellsStayClear() throws {
        let view = makeView()
        view.inverseDefaultBackgroundColor = .white
        let (_, cell) = try colors(view, Attribute(fg: .defaultColor, bg: .defaultInvertedColor, style: .none))
        XCTAssertEqual(cell.alphaComponent, 0)
    }

    func testReversedProgramColorsAreUnchanged() throws {
        let view = makeView()
        view.inverseDefaultBackgroundColor = .white
        let attribute = Attribute(fg: .ansi256(code: 1), bg: .ansi256(code: 4), style: .inverse)
        let withBackdrop = try colors(view, attribute)
        view.inverseDefaultBackgroundColor = nil
        let without = try colors(view, attribute)
        XCTAssertEqual(withBackdrop.0, without.0)
        XCTAssertEqual(withBackdrop.1, without.1)
    }

    func testWithoutABackdropSwiftTermKeepsItsOwnInversion() throws {
        let view = makeView()
        let (text, cell) = try colors(view, Attribute(fg: .defaultColor, bg: .defaultColor, style: .inverse))
        XCTAssertEqual(text, lightText.inverseColor())
        XCTAssertEqual(cell.alphaComponent, 0)
    }
}
