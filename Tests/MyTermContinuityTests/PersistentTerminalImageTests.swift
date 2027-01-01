import AppKit
import Darwin
import Foundation
import XCTest
@preconcurrency import SwiftTerm
@testable import MyTermContinuity

/// What `PersistentTerminalImageTests` and `PersistentTerminalImageOfflineTests` share.
@MainActor
class PersistentTerminalImageTestCase: XCTestCase {
    func imagePNG() throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 16, pixelsHigh: 16,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<16 { for x in 0..<16 {
            let offset = y * bitmap.bytesPerRow + x * 4
            pixels[offset] = 255; pixels[offset + 1] = 40; pixels[offset + 2] = 20; pixels[offset + 3] = 255
        } }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    func normalBuffer(_ checkpoint: Data) throws -> [String: Any] {
        let propertyList = try PropertyListSerialization.propertyList(from: checkpoint, format: nil)
        let envelope = try XCTUnwrap(propertyList as? [String: Any])
        let state = try XCTUnwrap(envelope["state"] as? [String: Any])
        return try XCTUnwrap(state["normalBuffer"] as? [String: Any])
    }

    func helperExecutable() throws -> URL {
        var directory = Bundle(for: Self.self).bundleURL
        for _ in 0..<6 {
            let executable = directory.appendingPathComponent("MyTermSessionHost")
            if FileManager.default.isExecutableFile(atPath: executable.path) { return executable }
            directory.deleteLastPathComponent()
        }
        throw SessionHostError.system("MyTermSessionHost build product is required for image continuity tests", ENOENT)
    }
}

@MainActor
final class PersistentTerminalImageTests: PersistentTerminalImageTestCase {
    func testMissingSeedGeometryCannotStartAShellThatWouldDropItsImages() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/myterm-no-image-geometry-\(UUID().uuidString.prefix(8))")
        try SessionHostSocket.prepareDirectory(folder)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("shell-started")
        let host = Process()
        host.executableURL = try helperExecutable()
        host.arguments = [folder.appendingPathComponent("s.sock").path, "/bin/sh", folder.path,
            "80", "25", "-c", "touch '\(marker.path)'"]
        var environment = ProcessInfo.processInfo.environment.merging(try SessionHostClientAuthentication.testEnvironment()) { _, new in new }
        environment.removeValue(forKey: "MYTERM_PERSISTENT_IMAGE_GEOMETRY")
        host.environment = environment
        host.standardOutput = FileHandle.nullDevice; host.standardError = FileHandle.nullDevice
        try host.run()
        host.waitUntilExit()
        XCTAssertNotEqual(host.terminationStatus, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "No shell may start before measured image placement geometry is available")
    }

    func testOversizedAndRepeatedImagesStayWithinCheckpointBudgetAndLeaveFollowingTextUsable() throws {
        let native = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 420),
                                  font: NSFont.monospacedSystemFont(ofSize: 15, weight: .regular))
        native.resize(cols: 80, rows: 25)
        let png = try imagePNG().base64EncodedString()
        native.feed(text: "\u{1b}]1337;File=inline=1;width=\(Int.max)px;height=64px:\(png)\u{7}after-oversize\r\n")
        let repetitions = 20
        for _ in 0..<repetitions {
            native.feed(text: "\u{1b}]1337;File=inline=1;width=1024px;height=256px;preserveAspectRatio=0:\(png)\u{7}")
        }
        native.feed(text: "image-budget-done")
        let checkpoint = try native.getTerminal().exportCheckpoint()
        let buffer = try normalBuffer(checkpoint)
        let lines = try XCTUnwrap(buffer["lines"] as? [[String: Any]])
        let images = lines.flatMap { $0["images"] as? [[String: Any]] ?? [] }
        XCTAssertGreaterThan(images.count, 0)
        let requestedStripes = repetitions * Int(ceil(256 / native.imageRenderingGeometry.cellSize.height))
        XCTAssertLessThan(images.count, requestedStripes, "Retention must be bounded across repeated images")
        XCTAssertLessThan(images.reduce(0) { $0 + (($1["data"] as? Data)?.count ?? 0) }, 24 * 1_024 * 1_024)
        let restored = Terminal(delegate: ImageTestDelegate())
        try restored.importCheckpoint(checkpoint)
        XCTAssertTrue(String(decoding: restored.getBufferAsData(kind: .normal), as: UTF8.self).contains("image-budget-done"))
    }

    func testDifferentRetainedHistoriesCannotChangeIncomingImageCursorPlacement() throws {
        func view(scrollback: Int) -> TerminalView {
            let result = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 420),
                font: NSFont.monospacedSystemFont(ofSize: 15, weight: .regular))
            result.resize(cols: 80, rows: 25)
            result.getTerminal().changeScrollback(scrollback)
            return result
        }
        let fullHistory = view(scrollback: 5_000)
        let elidedHistory = view(scrollback: 0)
        elidedHistory.authoritativeImageGeometry = fullHistory.imageRenderingGeometry
        let png = try imagePNG().base64EncodedString()
        for index in 0..<20 {
            let output = "\u{1b}]1337;File=inline=1;width=1024px;height=256px;preserveAspectRatio=0:\(png)\u{7}after-image-\(index)\r\n"
            fullHistory.feed(text: output)
            elidedHistory.feed(text: output)
        }
        let expected = try normalBuffer(fullHistory.getTerminal().exportCheckpoint())
        let actual = try normalBuffer(elidedHistory.getTerminal().exportCheckpoint())
        XCTAssertEqual(actual["x"] as? Int, expected["x"] as? Int)
        XCTAssertEqual(actual["y"] as? Int, expected["y"] as? Int)
        let expectedLines = try XCTUnwrap(expected["lines"] as? [[String: Any]])
        let actualLines = try XCTUnwrap(actual["lines"] as? [[String: Any]])
        XCTAssertGreaterThan(expectedLines.count, actualLines.count)
        XCTAssertEqual(expectedLines.suffix(25).compactMap { $0["cellData"] as? Data },
                       actualLines.suffix(25).compactMap { $0["cellData"] as? Data },
                       "Retaining fewer old stripes must not change visible text positions after an image")
    }
}

final class ImageTestDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}
