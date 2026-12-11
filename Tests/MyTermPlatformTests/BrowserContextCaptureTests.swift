import AppKit
import Foundation
import MyTermPlatform
import XCTest

final class BrowserContextCaptureTests: XCTestCase {
    func testDraftIncludesOnlyExplicitContextAndOptionalLocalScreenshotPath() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test/page"))
        let capture = BrowserContextCapture(url: url, title: "Page title", selectedText: "Selected words", screenshotPNG: Data([1]))
        XCTAssertEqual(capture.draft(), "Page: https://example.test/page\n\nTitle: Page title\n\nSelected page text:\nSelected words")
        XCTAssertTrue(capture.draft(screenshotPath: "/tmp/context.png").contains("Screenshot file on this Mac (read this image): /tmp/context.png"))
    }

    func testEmptySelectionDoesNotClaimWholePageText() throws {
        let capture = BrowserContextCapture(url: try XCTUnwrap(URL(string: "https://example.test")),
            title: "Page", selectedText: "", screenshotPNG: Data())
        XCTAssertFalse(capture.draft().contains("Selected page text"))
        XCTAssertFalse(capture.draft().contains("Screenshot"))
    }
    @MainActor
    func testCaptureReadsSelectedTextAndProducesRealPNGWithoutPresentingWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "browser-capture-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let page = directory.appending(path: "fixture.html")
        try "<html><head><title>Capture fixture</title></head><body><p id='context'>Selected context</p></body></html>"
            .write(to: page, atomically: true, encoding: .utf8)
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.webView
        try controller.load(url: page)
        let deadline = Date().addingTimeInterval(10)
        while controller.webView.isLoading || controller.webView.title != "Capture fixture" {
            guard Date() < deadline else { return XCTFail("Fixture did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try await controller.webView.evaluateJavaScript("const range = document.createRange(); range.selectNodeContents(document.getElementById('context')); window.getSelection().removeAllRanges(); window.getSelection().addRange(range);")
        let capture = try await controller.captureContext()
        XCTAssertEqual(capture.url, page)
        XCTAssertEqual(capture.title, "Capture fixture")
        XCTAssertEqual(capture.selectedText, "Selected context")
        XCTAssertTrue(capture.screenshotPNG.starts(with: [0x89, 0x50, 0x4e, 0x47]))
        XCTAssertFalse(window.isVisible)
        controller.webView.stopLoading()
        window.contentView = nil
    }

    @MainActor
    func testPageTextReturnsTruncatedVisibleTextAndNilForAnEmptyPage() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }

        let blank = await controller.pageText(maximumCharacters: 100)
        XCTAssertNil(blank)

        controller.webView.loadHTMLString("<html><body><p>first line</p><p>second line</p></body></html>", baseURL: nil)
        let deadline = Date().addingTimeInterval(10)
        while controller.webView.isLoading || controller.webView.url == nil {
            guard Date() < deadline else { return XCTFail("Fixture did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }

        let full = await controller.pageText(maximumCharacters: 1_000)
        XCTAssertEqual(full?.contains("first line"), true)
        XCTAssertEqual(full?.contains("second line"), true)
        let truncated = await controller.pageText(maximumCharacters: 5)
        XCTAssertEqual(truncated, "first")
    }

    @MainActor
    func testFindOccurrenceSelectsTheNthMatchFromTheTopWhateverIsSelected() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        controller.webView.loadHTMLString("""
            <html><body><p id='a'>Alpha one</p><p id='b'>alpha alpha two</p><p id='c'>nothing</p>
            <p id='d'>ALPHA three</p></body></html>
            """, baseURL: nil)
        let deadline = Date().addingTimeInterval(10)
        while controller.webView.isLoading || controller.webView.url == nil {
            guard Date() < deadline else { return XCTFail("Fixture did not load") }
            try await Task.sleep(for: .milliseconds(20))
        }

        func selectedParagraph() async throws -> String? {
            try await controller.webView.evaluateJavaScript(
                "window.getSelection().anchorNode ? window.getSelection().anchorNode.parentElement.id : null") as? String
        }
        let expected = [(0, "a"), (1, "b"), (2, "b"), (3, "d")]
        for (occurrence, paragraph) in expected {
            // Leave the selection somewhere else, as a previous find would.
            do {
                _ = try await controller.webView.evaluateJavaScript(
                    "(() => { const r = document.createRange(); r.selectNodeContents(document.getElementById('d')); const s = window.getSelection(); s.removeAllRanges(); s.addRange(r); return true; })()")
            } catch { return XCTFail("select: \(error)") }
            let found = await controller.findOccurrence("alpha", occurrence: occurrence)
            XCTAssertTrue(found, "occurrence \(occurrence)")
            let selected: String?
            do { selected = try await selectedParagraph() } catch { return XCTFail("read: \(error)") }
            XCTAssertEqual(selected, paragraph, "occurrence \(occurrence)")
        }
        let beyond = await controller.findOccurrence("alpha", occurrence: 4)
        XCTAssertFalse(beyond, "a fifth match does not exist, and the find must not wrap to the first")
    }
}
