import AppKit
@preconcurrency import WebKit
import MyTermCore
@testable import MyTermPlatform
import XCTest

@MainActor
final class BrowserSessionControllerOfflineTests: XCTestCase {
    func testEnabledLocalFileJavaScriptRunsPageAuthoredScript() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "myterm-local-page-script-test-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "index.html", directoryHint: .notDirectory)
        try Data(
            "<html><head><title>Before script</title><script>document.title = 'Script ran'</script></head></html>".utf8
        ).write(to: fileURL)
        let controller = BrowserSessionController(allowsLocalFileJavaScript: true)

        try controller.load(url: fileURL)

        let didLoad = try await waitUntilLoaded(fileURL, in: controller.webView)
        XCTAssertTrue(didLoad)
        let didRunScript = try await waitUntil(
            "the local page's authored script to update the title"
        ) {
            controller.webView.title == "Script ran"
        }
        XCTAssertTrue(didRunScript)
    }

    func testChangingLocalFileJavaScriptReloadsAnOpenFilePage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(
            path: "myterm-local-js-test-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appending(path: "index.html", directoryHint: .notDirectory)
        try Data("<html><body>Local file</body></html>".utf8).write(to: fileURL)
        let controller = BrowserSessionController()

        try controller.load(url: fileURL)
        let didLoad = try await waitUntilLoaded(fileURL, in: controller.webView)
        XCTAssertTrue(didLoad, "Timed out waiting for local WebKit navigation")
        guard didLoad else { return }
        controller.allowsLocalFileJavaScript = true

        XCTAssertEqual(controller.lastAction, .reload)
    }

    private func waitUntilLoaded(_ url: URL, in webView: WKWebView) async throws -> Bool {
        try await waitUntil("the WebKit navigation to finish") {
            webView.url == url && !webView.isLoading
        }
    }

    private func waitUntil(
        _ description: String,
        condition: @escaping @MainActor () -> Bool
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !condition() {
            guard clock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}
