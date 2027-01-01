import Darwin
import Foundation
import os
import XCTest
@preconcurrency import SwiftTerm
@testable import MyTermContinuity

final class SessionHostTests: XCTestCase {
    func testEndingDescriptionDecodesTheRawWaitStatus() {
        XCTAssertEqual(SessionHostEnding.describe(waitStatus: 3 << 8, stopReason: nil), "The shell exited with code 3.")
        XCTAssertEqual(SessionHostEnding.describe(waitStatus: SIGHUP, stopReason: "pane closed"),
                       "MyTerm stopped this terminal: pane closed. The shell was ended by signal 1 (Hangup: 1).")
        XCTAssertEqual(SessionHostEnding.describe(waitStatus: nil, stopReason: nil),
                       "The shell did not exit within 2 seconds of the hang-up and was killed.")
    }

    func testConcurrentCallersAllSeeANewPrivateDirectoryAsSecure() throws {
        // Dozens of panes restore at once, and each prepares the same new directory.
        for _ in 0..<20 {
            let parent = URL(fileURLWithPath: "/private/tmp/myterm-race-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: parent) }
            let directory = parent.appendingPathComponent("session-hosts")
            let failures = OSAllocatedUnfairLock(initialState: 0)
            DispatchQueue.concurrentPerform(iterations: 32) { _ in
                do { try SessionHostSocket.prepareDirectory(directory) } catch { failures.withLock { $0 += 1 } }
            }
            XCTAssertEqual(failures.withLock { $0 }, 0, "every concurrent caller must accept the directory it just created")
        }
    }

    func testDecoderHandlesFragmentedAndCoalescedFrames() throws {
        let first = try SessionHostMessage(kind: "output", bytes: Data([0, 1, 255]), sequence: 1).encoded()
        let second = try SessionHostMessage(kind: "output", bytes: Data("tail".utf8), sequence: 2).encoded()
        var decoder = SessionHostDecoder()
        XCTAssertTrue(try decoder.append(first.prefix(3)).isEmpty)
        XCTAssertTrue(try decoder.append(first.dropFirst(3).dropLast()).isEmpty)
        let messages = try decoder.append(first.suffix(1) + second)
        XCTAssertEqual(messages.map(\.sequence), [1, 2])
        XCTAssertEqual(messages[0].bytes, Data([0, 1, 255]))
    }

    func testDecoderRejectsOversizedAndIncompatibleMessages() throws {
        var decoder = SessionHostDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0xff, 0xff, 0xff, 0xff])))
        decoder = SessionHostDecoder()
        var message = SessionHostMessage(kind: "input")
        message.version = 99
        XCTAssertThrowsError(try decoder.append(message.encoded()))
    }

    func testPrivateDirectoryRejectsSymlinkAndBroadPermissions() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertThrowsError(try SessionHostSocket.prepareDirectory(directory))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        XCTAssertThrowsError(try SessionHostSocket.prepareDirectory(link))
    }

    func testOwnershipLockCannotBeAcquiredByAnotherHost() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/myterm-test-\(UUID().uuidString.prefix(8))")
        try SessionHostSocket.prepareDirectory(directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("owner.lock").path
        let first = try SessionHostSocket.acquireOwnership(path: path)
        XCTAssertThrowsError(try SessionHostSocket.acquireOwnership(path: path))
        close(first)
        let second = try SessionHostSocket.acquireOwnership(path: path)
        close(second)
    }

    func testViewportGeometryFitsWithinCheckpointScreenBudget() {
        let fitted = SessionHostGeometry.fit(columns: 1_024, rows: 1_024)
        XCTAssertEqual(fitted.columns, 1_024)
        XCTAssertEqual(fitted.rows, 256)
        XCTAssertEqual(fitted.columns * fitted.rows, SessionHostGeometry.maximumCellsPerBuffer)
    }

    func testBoundedCheckpointPreservesLatestScreenAndDoesNotTrimRunningHistory() throws {
        let delegate = CheckpointDelegate()
        var options = TerminalOptions.default
        options.cols = 80; options.rows = 25; options.scrollback = 100_000
        let terminal = Terminal(delegate: delegate, options: options)
        let history = (0..<30_000).map { "history-\($0)\r\n" }.joined()
        terminal.feed(buffer: Array(history.utf8)[...])
        terminal.feed(buffer: Array("latest-tail-marker".utf8)[...])
        XCTAssertThrowsError(try terminal.exportCheckpoint(), "the fixture must exceed the ordinary checkpoint cell bound")
        let retainedBefore = terminal.getBufferAsData(kind: .normal)
        let bounded = try terminal.exportBoundedCheckpoint()
        XCTAssertGreaterThan(bounded.omittedScrollbackLines, 0)
        XCTAssertLessThanOrEqual(bounded.bytes.count, 32 * 1_024 * 1_024)
        XCTAssertEqual(terminal.options.scrollback, 100_000)
        XCTAssertEqual(terminal.getBufferAsData(kind: .normal), retainedBefore)
        XCTAssertTrue(String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self).contains("history-0"))
        let restored = Terminal(delegate: delegate)
        try restored.importCheckpoint(bounded.bytes)
        XCTAssertEqual(restored.options.scrollback, 100_000)
        XCTAssertTrue(String(decoding: restored.getBufferAsData(kind: .normal), as: UTF8.self).contains("latest-tail-marker"))
        XCTAssertFalse(String(decoding: restored.getBufferAsData(kind: .normal), as: UTF8.self).contains("history-0\n"))
        terminal.feed(buffer: Array("-suffix".utf8)[...])
        restored.feed(buffer: Array("-suffix".utf8)[...])
        XCTAssertEqual(restored.buffer.x, terminal.buffer.x)
        XCTAssertEqual(restored.buffer.y, terminal.buffer.y)
        XCTAssertTrue(String(decoding: restored.getBufferAsData(kind: .normal), as: UTF8.self).contains("latest-tail-marker-suffix"))

        // Save/restore uses viewport rows. Removing old scrollback must not move a saved
        // cursor when a full-screen program restores it after attachment.
        terminal.feed(buffer: Array("\u{1b}[11;7H\u{1b}7\u{1b}[25;1H".utf8)[...])
        let savedCursorCheckpoint = try terminal.exportBoundedCheckpoint()
        let savedCursorRestored = Terminal(delegate: delegate)
        try savedCursorRestored.importCheckpoint(savedCursorCheckpoint.bytes)
        let continuation = Array("\u{1b}8saved-cursor-marker".utf8)
        terminal.feed(buffer: continuation[...])
        savedCursorRestored.feed(buffer: continuation[...])
        XCTAssertEqual(terminal.buffer.y, 10)
        XCTAssertEqual(savedCursorRestored.buffer.y, terminal.buffer.y)
        XCTAssertEqual(savedCursorRestored.buffer.x, terminal.buffer.x)
        let sourceTail = String(decoding: terminal.getBufferAsData(kind: .normal), as: UTF8.self).split(separator: "\n").suffix(25)
        let restoredTail = String(decoding: savedCursorRestored.getBufferAsData(kind: .normal), as: UTF8.self).split(separator: "\n").suffix(25)
        XCTAssertEqual(Array(restoredTail), Array(sourceTail))
    }
}

final class CheckpointDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
