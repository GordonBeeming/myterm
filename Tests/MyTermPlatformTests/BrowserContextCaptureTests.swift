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
        func selectionStart() async throws -> Int? {
            try await controller.webView.evaluateJavaScript(
                "window.getSelection().rangeCount ? window.getSelection().getRangeAt(0).startOffset : null") as? Int
        }
        let expected = [(0, "a", 0), (1, "b", 0), (2, "b", 6), (3, "d", 0)]
        for (occurrence, paragraph, offset) in expected {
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
            let start = try await selectionStart()
            XCTAssertEqual(start, offset, "occurrence \(occurrence) starts at this offset in its text")
        }
        let beyond = await controller.findOccurrence("alpha", occurrence: 4)
        XCTAssertFalse(beyond, "a fifth match does not exist, and the find must not wrap to the first")
    }

    @MainActor
    func testCancellingFindOccurrenceStopsItBeforeTouchingThePage() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        controller.webView.loadHTMLString("<html><body><p>alpha one</p><p>alpha two</p></body></html>", baseURL: nil)
        for _ in 0..<400 where controller.webView.isLoading || controller.webView.url == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        _ = try await controller.webView.evaluateJavaScript(
            "(() => { const r = document.createRange(); r.selectNodeContents(document.body); window.getSelection().addRange(r); return true; })()")

        let stepping = Task { await controller.findOccurrence("alpha", occurrence: 1) }
        stepping.cancel()
        let finished = await stepping.value
        XCTAssertFalse(finished)
        let kept = try await controller.webView.evaluateJavaScript("window.getSelection().toString()") as? String
        XCTAssertEqual(kept, "alpha one\n\nalpha two", "the person's selection was not cleared or moved")
    }

    @MainActor
    func testFindOccurrenceRefusesAnOccurrenceBeyondTheStepBudget() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let beyond = await controller.findOccurrence("alpha", occurrence: BrowserSessionController.maximumOccurrenceSteps)
        XCTAssertFalse(beyond)
    }

    @MainActor
    func testPageTextForACancelledCallerIsNilEvenWhenThePageHasText() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = controller.webView
        defer { controller.webView.stopLoading(); window.contentView = nil }
        controller.webView.loadHTMLString("<html><body><p>some text</p></body></html>", baseURL: nil)
        for _ in 0..<400 where controller.webView.isLoading || controller.webView.url == nil {
            try await Task.sleep(for: .milliseconds(25))
        }
        let read = Task { await controller.pageTextUnlessCancelled(maximumCharacters: 100) }
        read.cancel()
        let text = await read.value
        XCTAssertNil(text)
        let uncancelled = await controller.pageTextUnlessCancelled(maximumCharacters: 100)
        XCTAssertEqual(uncancelled, "some text")
    }
}
