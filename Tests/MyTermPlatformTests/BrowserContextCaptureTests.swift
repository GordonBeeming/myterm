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
    func testFindOccurrenceRefusesAnOccurrenceBeyondTheStepBudget() async throws {
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)
        let beyond = await controller.findOccurrence("alpha", occurrence: BrowserSessionController.maximumOccurrenceSteps)
        XCTAssertFalse(beyond)
    }
}
