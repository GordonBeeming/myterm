import AppKit
import Foundation
@testable import SwiftTerm
import XCTest

final class WezTermCheckpointOfflineTests: XCTestCase {
    private final class Delegate: TerminalViewDelegate {
        var replies: [UInt8] = []

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            replies.append(contentsOf: data)
        }
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    @MainActor
    func testPTYSnapshotRestoresBothBuffersAndContinuesWithoutClientReplies() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let fixture = environment["MYTERM_PTY_CHECKPOINT_FIXTURE"],
              let output = environment["MYTERM_PTY_OUTPUT_FIXTURE"] else {
            throw XCTSkip("Run Services/terminal-state/check.sh to exercise the PTY-to-SwiftTerm import")
        }
        let checkpoint = try Data(contentsOf: URL(fileURLWithPath: fixture))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: checkpoint) as? [String: Any])
        let sequence = try XCTUnwrap(envelope["sequence"] as? UInt64)
        let continuation = try Data(contentsOf: URL(fileURLWithPath: output))
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 180, height: 96))
        view.authoritativeImageGeometry = TerminalImageGeometry(
            cellSize: CGSize(width: 9, height: 16),
            viewportSize: CGSize(width: 180, height: 96),
            displayScale: 1
        )
        let delegate = Delegate()
        view.terminalDelegate = delegate
        view.sendsTerminalResponses = false
        view.feed(text: "previous")
        let terminal = view.getTerminal()

        XCTAssertThrowsError(try view.importWezTermCheckpoint(checkpoint, expectedSequence: sequence + 1))
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "p")

        view.authoritativeImageGeometry?.cellSize.width = 8.5
        var malformed = envelope
        var state = try XCTUnwrap(envelope["state"] as? [String: Any])
        state["cellPixels"] = [0, 16]
        malformed["state"] = state
        let invalidCheckpoint = try JSONSerialization.data(withJSONObject: malformed)
        XCTAssertThrowsError(try view.importWezTermCheckpoint(invalidCheckpoint, expectedSequence: sequence)) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .corrupt("bridge image geometry"))
        }
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "p")

        try view.importWezTermCheckpoint(checkpoint, expectedSequence: sequence)
        XCTAssertEqual(terminal.cols, 20)
        XCTAssertEqual(terminal.rows, 6)
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "a")
        view.feed(byteArray: Array(continuation)[...])
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "o")
        XCTAssertTrue(delegate.replies.isEmpty)
    }
}
