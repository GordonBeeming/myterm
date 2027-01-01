import SwiftTerm
import XCTest
@testable import MyTermCompanion

/// `server-screen.json` is a screen a real myterm-server sent this app: 120 numbered lines,
/// coloured text and wide characters on the normal screen, then a program on the alternate one.
final class ServerScreenTests: XCTestCase {
    private static let sequence: UInt64 = 178

    @MainActor
    private func restoredView() throws -> TerminalView {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "server-screen", withExtension: "json"))
        let state = TerminalSurfaceState(route: route())
        state.presentNativeCheckpoint(try Data(contentsOf: url), sequence: Self.sequence, generation: UUID())
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        view.sendsTerminalResponses = false
        try state.restoreScreen(into: view)
        return view
    }

    private func route() -> TerminalRoute {
        TerminalRoute(connectionID: ServerConnectionID(relayOrigin: "https://relay.example", accountID: UUID(),
                                                       serverID: "server"),
                      workspaceID: UUID(), groupID: UUID(), tabID: UUID(), sessionID: UUID(), title: "Terminal")
    }

    @MainActor
    private func text(_ terminal: Terminal) -> String {
        String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    }

    @MainActor
    func testAServerScreenRestoresTheProgramOnTheAlternateScreen() throws {
        let terminal = try restoredView().getTerminal()

        XCTAssertEqual(terminal.cols, 43)
        XCTAssertEqual(terminal.rows, 38)
        XCTAssertTrue(terminal.isCurrentBufferAlternate)
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "A")
        XCTAssertEqual(terminal.getCharacter(col: 10, row: 0), "画")
        XCTAssertEqual(terminal.getCharData(col: 10, row: 0)?.width, 2)
        XCTAssertEqual(terminal.getCharData(col: 0, row: 0)?.attribute.fg, .ansi256(code: 3))
    }

    @MainActor
    func testLeavingTheProgramShowsTheColoursWideCharactersAndScrollbackBehindIt() throws {
        let view = try restoredView()

        view.feed(text: "\u{1b}[?1049l")

        let terminal = view.getTerminal()
        let shown = text(terminal)
        // A wide character fills two cells, and the second holds nothing.
        XCTAssertTrue(shown.replacingOccurrences(of: "\u{0}", with: "").contains("wide 漢字 かな "), shown)
        // The buffer's text cannot spell a character outside the basic plane, so the cell is asked.
        let row = try XCTUnwrap((0..<terminal.rows).first { terminal.getCharacter(col: 0, row: $0) == "w" })
        XCTAssertEqual(terminal.getCharacter(col: 15, row: row), "🚀")
        XCTAssertEqual(terminal.getCharData(col: 15, row: row)?.width, 2)
        XCTAssertTrue(shown.contains("red green bold-on-blue"))
        XCTAssertTrue(shown.contains("\n1\n2\n3\n"), "lines that had scrolled off are kept")
        // The command typed at the prompt names it; the program's own line is gone.
        XCTAssertFalse(shown.contains("\nALTERNATE"))
    }

    /// `server-screen-picture.json` is a server screen holding one kitty picture two cells wide.
    /// Its pixels are replaced here: a left one and a right one, each red, green, blue, alpha.
    @MainActor
    private func render(left: [UInt8], right: [UInt8]) throws -> Pixels {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "server-screen-picture", withExtension: "json"))
        var checkpoint = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var screen = try XCTUnwrap(checkpoint["state"] as? [String: Any])
        var graphics = try XCTUnwrap(screen["graphics"] as? [[String: Any]])
        graphics[0]["width"] = 2
        graphics[0]["rgba"] = Data(left + right).base64EncodedString()
        screen["graphics"] = graphics
        checkpoint["state"] = screen

        let state = TerminalSurfaceState(route: route())
        state.presentNativeCheckpoint(try JSONSerialization.data(withJSONObject: checkpoint),
                                      sequence: 9, generation: UUID())
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 180, height: 96))
        view.sendsTerminalResponses = false
        try state.restoreScreen(into: view)
        return try Pixels(view)
    }

    @MainActor
    func testAServerScreenShowsItsPicture() throws {
        let shown = try render(left: [255, 0, 0, 255], right: [0, 0, 255, 255])

        XCTAssertNotNil(shown.middle { $0.red > 200 && $0.green < 60 && $0.blue < 60 })
        XCTAssertNotNil(shown.middle { $0.blue > 200 && $0.red < 60 && $0.green < 60 })
    }

    @MainActor
    func testTheTransparentPartOfAPictureShowsTheTerminalBehindIt() throws {
        let opaque = try render(left: [255, 0, 0, 255], right: [0, 0, 255, 255])
        let blue = try XCTUnwrap(opaque.middle { $0.blue > 200 && $0.red < 60 && $0.green < 60 })

        let shown = try render(left: [255, 0, 0, 255], right: [0, 0, 255, 0])

        XCTAssertNotNil(shown.middle { $0.red > 200 && $0.green < 60 && $0.blue < 60 })
        XCTAssertNil(shown.middle { $0.blue > 200 && $0.red < 60 && $0.green < 60 })
        // The far corner has nothing on it.
        XCTAssertEqual(shown.color(x: blue.x, y: blue.y), shown.color(x: shown.width - 1, y: shown.height - 1))
    }

    private struct Color: Equatable {
        let red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8
    }

    private struct Pixels {
        let width: Int
        let height: Int
        private let bytes: [UInt8]

        @MainActor
        init(_ view: UIView) throws {
            width = Int(view.bounds.width)
            height = Int(view.bounds.height)
            var buffer = [UInt8](repeating: 0, count: width * height * 4)
            let (columns, rows) = (width, height)
            try buffer.withUnsafeMutableBytes { raw in
                let context = try XCTUnwrap(CGContext(
                    data: raw.baseAddress, width: columns, height: rows, bitsPerComponent: 8,
                    bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                // UIKit draws from the top left.
                context.translateBy(x: 0, y: CGFloat(rows))
                context.scaleBy(x: 1, y: -1)
                view.layer.render(in: context)
            }
            bytes = buffer
        }

        func color(x: Int, y: Int) -> Color {
            let index = (y * width + x) * 4
            return Color(red: bytes[index], green: bytes[index + 1], blue: bytes[index + 2], alpha: bytes[index + 3])
        }

        /// The middle of the area whose colour matches.
        func middle(where matches: (Color) -> Bool) -> (x: Int, y: Int)? {
            var found: [(x: Int, y: Int)] = []
            for y in 0..<height {
                for x in 0..<width where matches(color(x: x, y: y)) { found.append((x, y)) }
            }
            guard !found.isEmpty else { return nil }
            return (found.map(\.x).reduce(0, +) / found.count, found.map(\.y).reduce(0, +) / found.count)
        }
    }

    @MainActor
    func testAServerScreenAtTheWrongSequenceIsRefused() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "server-screen", withExtension: "json"))
        let state = TerminalSurfaceState(route: route())
        state.presentNativeCheckpoint(try Data(contentsOf: url), sequence: 1, generation: UUID())

        XCTAssertThrowsError(try state.restoreScreen(into: TerminalView(frame: .zero)))
    }
}
