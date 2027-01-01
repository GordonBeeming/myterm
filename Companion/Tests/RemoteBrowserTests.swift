import MyTermCore
import WebKit
import MyTermRemote
import XCTest
@testable import MyTermCompanion

@MainActor
final class RemoteBrowserTests: XCTestCase {
    private let scopeID = UUID(uuidString: "0A1B2C3D-0000-4000-8000-00000000ABCD") ?? UUID()

    func testNavigationRejectsSchemesThatEscapeProxy() {
        for address in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hello", "ftp://example.com", "https://user:password@example.com"] {
            XCTAssertNil(NativeRemoteBrowser.addressURL(address))
        }
        XCTAssertEqual(NativeRemoteBrowser.addressURL("localhost:3000")?.absoluteString, "https://localhost:3000")
        XCTAssertEqual(NativeRemoteBrowser.addressURL("http://localhost:3000/path")?.host, "localhost")
    }

    func testAFileAddressIsShownAsTheServersPath() throws {
        let file = URL(fileURLWithPath: "/srv/artifacts/My report.html")
        let served = try XCTUnwrap(RemoteFileSchemeHandler.url(for: file))
        XCTAssertEqual(browser().displayURL(served)?.path, file.path)
        XCTAssertNil(RemoteBrowserView.captureSourceURL(served))
        XCTAssertEqual(RemoteBrowserView.captureSourceURL(browser().displayURL(served))?.path, file.path)
    }

    func testOnlyAServersFileMayLeadToAnother() async throws {
        let browser = browser()
        let page = try XCTUnwrap(RemoteFileSchemeHandler.url(for: URL(fileURLWithPath: "/srv/site/index.html")))
        let next = try XCTUnwrap(RemoteFileSchemeHandler.url(for: URL(fileURLWithPath: "/srv/site/next.html")))
        let followed = await browser.followed(next, from: page)
        XCTAssertEqual(followed, next)
        let absolute = await browser.followed(URL(fileURLWithPath: "/srv/site/next.html"), from: page)
        XCTAssertEqual(absolute, next)
        for other in [nil, URL(string: "https://example.com/")] {
            let refused = await browser.followed(next, from: other)
            XCTAssertNil(refused)
            XCTAssertNotNil(browser.error)
        }
    }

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

    func testNativeRoutingKeepsDomainNamesAndDetectsLegacyLoopbackAddresses() throws {
        XCTAssertFalse(NativeRemoteBrowser.blocksAddress(try XCTUnwrap(URL(string: "https://abc.cc"))))
        for host in ["127.1", "2130706433", "0x7f000001", "localhost."] {
            XCTAssertTrue(NativeRemoteBrowser.blocksAddress(try XCTUnwrap(URL(string: "http://\(host)"))))
        }
    }

    /// Every name is on the internet except the ones under `office.test`.
    private func browser() -> NativeRemoteBrowser {
        let browser = NativeRemoteBrowser { host in
            [host.hasSuffix("office.test") ? Data([10, 0, 0, 7]) : Data([93, 184, 216, 34])]
        }
        browser.prepare(scopeID: scopeID)
        return browser
    }

    private func url(_ text: String) throws -> URL { try XCTUnwrap(URL(string: text)) }

    func testATypedAddressConnectsAndIsHandedOnForTheSharedTab() throws {
        let browser = browser()
        var destinations: [URL] = []
        var typed: [URL] = []
        for address in ["http://127.0.0.1:3000/", "example.com", "localhost:4000"] {
            browser.address = address
            browser.submit(connect: { destinations.append($0) }, typed: { typed.append($0) })
        }
        XCTAssertEqual(destinations.map(\.absoluteString),
                       ["http://127.0.0.1:3000/", "https://example.com", "http://localhost:4000"])
        XCTAssertEqual(typed, destinations)
        XCTAssertNil(browser.error)
    }

    func testAPublicPageCannotReachTheServersNetwork() async throws {
        let browser = browser()
        let page = try url("https://example.com/")
        for text in ["http://localhost:3000/", "http://192.168.1.20/", "http://[::1]/",
                     "https://nas.office.test/", "http://abc.myterm-local.invalid/"] {
            browser.error = nil
            let next = await browser.followed(try url(text), from: page)
            XCTAssertNil(next, text)
            XCTAssertEqual(browser.error, NativeRemoteBrowser.publicTabCopy, text)
        }
        let elsewhere = await browser.followed(try url("https://example.org/"), from: page)
        XCTAssertEqual(elsewhere, try url("https://example.org/"))
    }

    func testAPageOfTheServersReachesTheRestOfItsNetwork() async throws {
        let browser = browser()
        await browser.open(try url("http://localhost:3000"))
        let page = try url("http://\(try XCTUnwrap(browser.reach?.matchDomains.first)):3000/")
        let local = RemoteLoopback.virtualURL(try url("http://localhost:3000"), scope: scopeID)
        for text in ["http://localhost:9000/", "http://192.168.1.20/", "https://nas.office.test/"] {
            let next = await browser.followed(try url(text), from: try XCTUnwrap(local))
            XCTAssertNotNil(next, "\(text) from \(page)")
        }
        XCTAssertNil(browser.error)
    }

    func testOnlyPrivateNamesAreAddedToWhatTheProxyTakes() async throws {
        let browser = browser()
        await browser.open(try url("https://example.com"))
        XCTAssertEqual(browser.reach?.proxiedNames, [])
        XCTAssertFalse(try XCTUnwrap(browser.reach?.matchDomains).contains(""))

        await browser.open(try url("https://nas.office.test"))
        XCTAssertEqual(browser.reach?.proxiedNames, ["nas.office.test"])
    }

    func testAddressBarShowsTheRealNameNotTheVirtualOne() throws {
        let browser = browser()
        for host in ["localhost", "192.168.1.20", "[::1]"] {
            let virtual = try XCTUnwrap(RemoteLoopback.virtualURL(try url("http://\(host):3000/app?x=1#y"), scope: scopeID))
            XCTAssertEqual(browser.displayURL(virtual)?.absoluteString, "http://\(host):3000/app?x=1#y")
        }
        let other = try url("https://example.com/")
        XCTAssertEqual(browser.displayURL(other), other)
        XCTAssertNil(browser.displayURL(nil))
    }

    func testCaptureNeverExposesTheVirtualLoopbackHost() throws {
        let url = URL(string: "http://abc.myterm-loopback.localhost:3000/")
        XCTAssertNil(RemoteBrowserView.captureSourceURL(url))
        let local = URL(string: "http://abc.myterm-local.invalid:3000/")
        XCTAssertNil(RemoteBrowserView.captureSourceURL(local))
    }

    private func newWindow(_ browser: NativeRemoteBrowser, _ method: String, _ text: String,
                           hasTargetFrame: Bool = false, from page: URL) async throws -> URLRequest? {
        var request = URLRequest(url: try url(text))
        request.httpMethod = method
        return await browser.newWindowRequest(request, hasTargetFrame: hasTargetFrame, from: page)
    }

    func testNewWindowsFollowTheSameRulesAndRefuseLocalFormPosts() async throws {
        let browser = browser()
        await browser.open(try url("http://localhost:3000"))
        let page = try XCTUnwrap(RemoteLoopback.virtualURL(try url("http://localhost:3000"), scope: scopeID))

        for text in ["http://localhost:3000/login", page.absoluteString, "http://192.168.1.20/x"] {
            browser.error = nil
            let refused = try await newWindow(browser, "POST", text, from: page)
            XCTAssertNil(refused, text)
            XCTAssertEqual(browser.error, NativeRemoteBrowser.localFormCopy, text)
        }

        let local = try await newWindow(browser, "GET", "http://localhost:4000/page?x=1#top", from: page)
        XCTAssertEqual(local?.url, RemoteLoopback.virtualURL(try url("http://localhost:4000/page?x=1#top"),
                                                             scope: scopeID))
        XCTAssertNil(browser.error)

        let post = try await newWindow(browser, "POST", "https://example.com/form", from: page)
        XCTAssertEqual(post?.url?.host, "example.com")
        let targeted = try await newWindow(browser, "GET", "http://localhost:3000/page",
                                           hasTargetFrame: true, from: page)
        XCTAssertNil(targeted, "A navigation that targets an existing frame is not a new window")
    }

}
