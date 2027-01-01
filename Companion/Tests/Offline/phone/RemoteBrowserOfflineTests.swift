import MyTermCore
import WebKit
import MyTermRemote
import XCTest
@testable import MyTermCompanion

@MainActor
final class RemoteBrowserOfflineTests: XCTestCase {
    private let scopeID = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD") ?? UUID()

    func testAFileTabLoadsFromItsServerWithWhatIsBesideIt() async throws {
        let files = ["/srv/site/index.html": "<img id=p src='pixel.svg'><script src='part.js'></script>"
                        + "<script src='/etc/secret.js'></script>",
                     "/srv/site/pixel.svg": "<svg xmlns='http://www.w3.org/2000/svg' width='7' height='7'/>",
                     "/srv/site/part.js": "window.part = 'loaded'",
                     "/etc/secret.js": "window.secret = 'loaded'"]
        let browser = browser()
        defer { browser.stop() }
        let endpoint = RemoteBrowserProxyEndpoint(protocolKind: .socks5, port: 9, username: "u", password: "p")
        try await browser.start(endpoint, url: URL(fileURLWithPath: "/srv/site/index.html"), scopeID: scopeID,
                                dataStore: .nonPersistent()) { path, _ in
            AsyncThrowingStream { continuation in
                guard let text = files[path] else { return continuation.finish(throwing: RemoteError.offline) }
                let data = Data(text.utf8)
                continuation.yield(AccountFileChunk(size: Int64(data.count), offset: 0, data: data))
                continuation.finish()
            }
        }
        let web = try XCTUnwrap(browser.webView)
        let script = "window.part + '|' + document.getElementById('p')?.naturalWidth + '|' + window.secret"
        var seen = ""
        for _ in 0..<100 where seen != "loaded|7|undefined" {
            seen = (try? await web.evaluateJavaScript(script)) as? String ?? ""
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(seen, "loaded|7|undefined")
        XCTAssertNil(browser.error)
        XCTAssertEqual(browser.displayURL(web.url)?.path, "/srv/site/index.html")

        _ = try? await web.evaluateJavaScript("location.href = '/etc/passwd'")
        for _ in 0..<50 where browser.error == nil { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(browser.error, "A page can only open files in its own folder on the server.")
    }

    /// Every name is on the internet except the ones under `office.test`.
    private func browser() -> NativeRemoteBrowser {
        let browser = NativeRemoteBrowser { host in
            [host.hasSuffix("office.test") ? Data([10, 0, 0, 7]) : Data([93, 184, 216, 34])]
        }
        browser.prepare(scopeID: scopeID)
        return browser
    }
}
