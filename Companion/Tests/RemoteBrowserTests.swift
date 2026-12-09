import MyTermCore
import WebKit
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

    func testHostFileURLUsesVirtualRemoteOrigin() {
        let url = URL(fileURLWithPath: "/Users/host/artifacts/My report.html")
        let remote = NativeRemoteBrowser.remoteURL(url, artifactHost: "test-session.myterm-artifact.invalid")
        XCTAssertEqual(remote.scheme, "http")
        XCTAssertEqual(remote.host, "test-session.myterm-artifact.invalid")
        XCTAssertEqual(remote.path, "/My report.html")
        XCTAssertFalse(remote.absoluteString.contains("/Users/host"))
    }

    func testCapturePreservesNestedArtifactPathAndRejectsTraversal() throws {
        let source = URL(fileURLWithPath: "/Users/host/artifacts/report.html")
        let nested = URL(fileURLWithPath: "/Users/host/artifacts/images/details.html")
        let native = NativeRemoteBrowser.remoteURL(nested, source: source, artifactHost: "test-session.myterm-artifact.invalid")
        XCTAssertEqual(native.path, "/images/details.html")
        XCTAssertEqual(RemoteBrowserView.captureSourceURL(native, source: source, artifactHost: "test-session.myterm-artifact.invalid"), nested)
        XCTAssertNil(RemoteBrowserView.captureSourceURL(URL(string: "http://test-session.myterm-artifact.invalid/../secret"), source: source, artifactHost: "test-session.myterm-artifact.invalid"))
    }

    func testNativeRoutingKeepsDomainNamesAndDetectsLegacyLoopbackAddresses() throws {
        XCTAssertFalse(NativeRemoteBrowser.blocksAddress(try XCTUnwrap(URL(string: "https://abc.cc"))))
        for host in ["127.1", "2130706433", "0x7f000001", "localhost."] {
            XCTAssertTrue(NativeRemoteBrowser.blocksAddress(try XCTUnwrap(URL(string: "http://\(host)"))))
        }
    }

    func testSubmittingAnAddressWithoutAWebViewConnectsOnlyForAllowedHosts() throws {
        let browser = NativeRemoteBrowser()
        var destinations: [URL] = []
        browser.address = "http://127.0.0.1:3000/"
        browser.submit { destinations.append($0) }
        XCTAssertTrue(destinations.isEmpty)
        XCTAssertNotNil(browser.error)

        browser.address = "example.com"
        browser.submit { destinations.append($0) }
        XCTAssertEqual(destinations, [try XCTUnwrap(URL(string: "https://example.com"))])
        XCTAssertNil(browser.error)
    }

    func testHostKindsClassifyLoopbackAndAddressLiterals() {
        for host in ["localhost", "LOCALHOST.", "app.localhost", "127.0.0.1", "127.1", "2130706433", "0x7f000001", "0177.0.0.1", "[::1]", "::1"] {
            XCTAssertEqual(NativeRemoteBrowser.hostKind(host), .loopback, host)
        }
        for host in ["192.168.1.20", "10.0.0.1", "0.0.0.0", "8.8.8.8", "fe80::1", "[::ffff:127.0.0.1]"] {
            XCTAssertEqual(NativeRemoteBrowser.hostKind(host), .address, host)
        }
        for host in ["example.com", "abc.cc", "myterm-test.invalid", "mac.local"] {
            XCTAssertEqual(NativeRemoteBrowser.hostKind(host), .name, host)
        }
    }

    func testAnchorFollowsTheTabURL() throws {
        func anchor(_ text: String?) -> NativeRemoteBrowser.Anchor {
            NativeRemoteBrowser.anchor(for: text.flatMap(URL.init(string:)))
        }
        XCTAssertEqual(anchor(nil), .publicHost)
        XCTAssertEqual(anchor("https://example.com/"), .publicHost)
        XCTAssertEqual(anchor("file:///Users/host/report.html"), .publicHost)
        XCTAssertEqual(anchor("http://localhost:3000"), .loopback(host: "localhost"))
        XCTAssertEqual(anchor("http://127.0.0.2:8080"), .loopback(host: "127.0.0.2"))
        XCTAssertEqual(anchor("http://[::1]:3000"), .loopback(host: "::1"))
        XCTAssertEqual(anchor("http://192.168.1.20:8080"), .address(host: "192.168.1.20"))
    }

    func testVirtualURLKeepsPortPathQueryAndFragment() throws {
        let virtual = "abc.myterm-loopback.invalid"
        let url = try XCTUnwrap(URL(string: "http://localhost:5173/a/b%20c?x=1&y=2#top"))
        XCTAssertEqual(NativeRemoteBrowser.virtualURL(url, virtualHost: virtual)?.absoluteString,
                       "http://abc.myterm-loopback.invalid:5173/a/b%20c?x=1&y=2#top")
        let noPort = try XCTUnwrap(URL(string: "http://127.0.0.1/"))
        XCTAssertEqual(NativeRemoteBrowser.virtualURL(noPort, virtualHost: virtual)?.absoluteString,
                       "http://abc.myterm-loopback.invalid/")
        let ipv6 = try XCTUnwrap(URL(string: "http://[::1]:3000/x"))
        XCTAssertEqual(NativeRemoteBrowser.virtualURL(ipv6, virtualHost: virtual)?.absoluteString,
                       "http://abc.myterm-loopback.invalid:3000/x")
        XCTAssertNil(NativeRemoteBrowser.virtualURL(try XCTUnwrap(URL(string: "https://localhost:3000/")), virtualHost: virtual))
    }

    func testLoopbackTabRefusesHTTPSAndOtherLocalHosts() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        XCTAssertTrue(browser.checkHost(try XCTUnwrap(URL(string: "http://localhost:9000/"))))
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "http://127.0.0.1:9000/"))),
                       "The tab's exact host is the grant, so another loopback spelling is refused")
        XCTAssertEqual(browser.error, "This tab can only reach localhost.")
        browser.error = nil
        XCTAssertTrue(browser.checkHost(try XCTUnwrap(URL(string: "https://example.com/"))))
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "https://localhost:3000/"))))
        XCTAssertEqual(browser.error, NativeRemoteBrowser.httpsLoopbackCopy)
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "http://192.168.1.20/"))))
        XCTAssertEqual(browser.error, "This tab can only reach localhost.")
    }

    func testAddressTabReachesOnlyItsOwnHost() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://192.168.1.20:8080"), scopeID: scopeID)
        XCTAssertTrue(browser.checkHost(try XCTUnwrap(URL(string: "http://192.168.1.20:9090/x"))))
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "http://192.168.1.21/"))))
        XCTAssertEqual(browser.error, "This tab can only reach 192.168.1.20.")
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "https://192.168.1.20/"))))
        XCTAssertEqual(browser.error, NativeRemoteBrowser.httpsLocalCopy)
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "http://localhost:3000/"))))
        XCTAssertEqual(browser.error, "This tab can only reach 192.168.1.20.")
    }

    func testPublicTabRefusesLocalHostsWithTheOpenOnMacCopy() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "https://example.com"), scopeID: scopeID)
        for text in ["http://localhost:3000/", "http://127.0.0.1/", "http://192.168.1.20/", "http://[::1]/"] {
            browser.error = nil
            XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: text))), text)
            XCTAssertEqual(browser.error, "Open localhost or IP addresses from a Mac browser pane first.")
        }
    }

    func testAddressBarShowsTheLoopbackNameNotTheVirtualHost() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        let virtual = try XCTUnwrap(URL(string: "http://\(browser.virtualHost):3000/app?x=1#y"))
        XCTAssertEqual(browser.displayURL(virtual)?.absoluteString, "http://localhost:3000/app?x=1#y")
        let other = try XCTUnwrap(URL(string: "https://example.com/"))
        XCTAssertEqual(browser.displayURL(other), other)
        XCTAssertNil(browser.displayURL(nil))
    }

    func testAddressTabUsesTheLocalVirtualHostAndMapsBack() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://192.168.1.20:8080"), scopeID: scopeID)
        XCTAssertEqual(browser.virtualHost, "f1145594e13421de4ebb4c7a20c1ee75.myterm-local.invalid")
        let virtual = try XCTUnwrap(URL(string: "http://\(browser.virtualHost):9090/x"))
        XCTAssertEqual(browser.displayURL(virtual)?.absoluteString, "http://192.168.1.20:9090/x")
        browser.setAnchor(URL(string: "http://[::1]:3000"), scopeID: scopeID)
        XCTAssertEqual(browser.virtualHost, "212c6807c20f6f7b15bb94cc9675dd6a.myterm-loopback.invalid")
        browser.setAnchor(URL(string: "http://[::1]:3000"), scopeID: scopeID)
        XCTAssertEqual(browser.virtualHost, "212c6807c20f6f7b15bb94cc9675dd6a.myterm-loopback.invalid",
                       "The name must survive a restart of the same tab")
        let loopback = try XCTUnwrap(URL(string: "http://\(browser.virtualHost):3000/"))
        XCTAssertEqual(browser.displayURL(loopback)?.absoluteString, "http://[::1]:3000/")
    }

    func testVirtualLabelMatchesTheMacTestVector() {
        let tab = UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID()
        XCTAssertEqual(NativeRemoteBrowser.virtualLabel(scopeID: tab, host: "localhost"),
                       "1a961ffa086b03a4a16a88aa08a57295")
        XCTAssertEqual(NativeRemoteBrowser.virtualHost(for: .loopback(host: "localhost"), scopeID: tab),
                       "1a961ffa086b03a4a16a88aa08a57295.myterm-loopback.invalid")
        XCTAssertEqual(NativeRemoteBrowser.virtualLabel(scopeID: tab, host: "[LOCALHOST.]"),
                       "1a961ffa086b03a4a16a88aa08a57295", "Brackets, case and trailing dots are canonicalized away")
        XCTAssertNotEqual(NativeRemoteBrowser.virtualLabel(scopeID: tab, host: "127.0.0.1"),
                          "1a961ffa086b03a4a16a88aa08a57295", "Each host in a tab is its own origin")
    }

    func testTabsOnTheSameProfileShareAVirtualHostAndProfilesDiffer() throws {
        let profile = UUID()
        let otherProfile = UUID()
        let url = URL(string: "http://localhost:3000")
        let first = NativeRemoteBrowser()
        let second = NativeRemoteBrowser()
        let elsewhere = NativeRemoteBrowser()
        first.setAnchor(url, scopeID: profile)
        second.setAnchor(url, scopeID: profile)
        elsewhere.setAnchor(url, scopeID: otherProfile)
        XCTAssertEqual(first.virtualHost, second.virtualHost)
        XCTAssertNotEqual(first.virtualHost, elsewhere.virtualHost)
        second.setAnchor(URL(string: "http://127.0.0.1:3000"), scopeID: profile)
        XCTAssertNotEqual(first.virtualHost, second.virtualHost, "Each host keeps its own origin")
    }

    func testCaptureNeverExposesTheVirtualLoopbackHost() throws {
        let url = URL(string: "http://abc.myterm-loopback.invalid:3000/")
        XCTAssertNil(RemoteBrowserView.captureSourceURL(url, source: nil, artifactHost: "x.myterm-artifact.invalid"))
        let local = URL(string: "http://abc.myterm-local.invalid:3000/")
        XCTAssertNil(RemoteBrowserView.captureSourceURL(local, source: nil, artifactHost: "x.myterm-artifact.invalid"))
    }

    func testBareLoopbackAddressOnALoopbackTabDefaultsToHTTP() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        browser.address = "localhost:4000"
        var destinations: [URL] = []
        browser.submit { destinations.append($0) }
        XCTAssertEqual(destinations.map(\.absoluteString), ["http://localhost:4000"])
        XCTAssertNil(browser.error)
    }

    private func newWindow(_ browser: NativeRemoteBrowser, _ method: String, _ url: String,
                           hasTargetFrame: Bool = false) throws -> URLRequest? {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        request.httpMethod = method
        return browser.newWindowRequest(request, hasTargetFrame: hasTargetFrame)
    }

    func testNewWindowFormPostsToLocalHostsAreRefusedNotLoadedAsGets() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        for url in ["http://localhost:3000/login", "http://\(browser.virtualHost):3000/login", "http://192.168.1.20/x"] {
            browser.error = nil
            XCTAssertNil(try newWindow(browser, "POST", url), url)
            XCTAssertEqual(browser.error, NativeRemoteBrowser.localFormCopy, url)
        }
    }

    func testNewWindowLocalGetsLoadUnderTheVirtualHost() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        let request = try XCTUnwrap(try newWindow(browser, "GET", "http://localhost:4000/page?x=1#top"))
        XCTAssertEqual(request.url?.absoluteString, "http://\(browser.virtualHost):4000/page?x=1#top")
        XCTAssertNil(browser.error)
        XCTAssertEqual(browser.address, "http://localhost:4000/page?x=1#top")
    }

    func testNewWindowKeepsNonLocalAndOtherBehaviour() throws {
        let browser = NativeRemoteBrowser()
        browser.setAnchor(URL(string: "http://localhost:3000"), scopeID: scopeID)
        let post = try XCTUnwrap(try newWindow(browser, "POST", "https://example.com/form"))
        XCTAssertEqual(post.url?.host, "example.com")
        XCTAssertNil(browser.error)
        XCTAssertNil(try newWindow(browser, "GET", "http://localhost:3000/page", hasTargetFrame: true),
                     "A navigation that targets an existing frame is not a new window")
        XCTAssertNil(try newWindow(browser, "GET", "http://192.168.1.20/"), "Another local host stays refused")
        XCTAssertEqual(browser.error, "This tab can only reach localhost.")
    }

    func testEveryIPv6SpellingOfLoopbackPicksTheLoopbackSuffix() throws {
        for host in ["::1", "0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001", "::0001"] {
            XCTAssertEqual(NativeRemoteBrowser.hostKind(host), .loopback, host)
            XCTAssertEqual(NativeRemoteBrowser.hostKind("[\(host)]"), .loopback, host)
        }
        for host in ["::2", "::", "fe80::1", "::ffff:127.0.0.1", "1::1"] {
            XCTAssertEqual(NativeRemoteBrowser.hostKind(host), .address, host)
        }
        let spelled = try XCTUnwrap(URL(string: "http://[0:0:0:0:0:0:0:1]:3000/"))
        let anchor = NativeRemoteBrowser.anchor(for: spelled)
        XCTAssertEqual(anchor, .loopback(host: "0:0:0:0:0:0:0:1"))
        let label = NativeRemoteBrowser.virtualLabel(scopeID: scopeID, host: "0:0:0:0:0:0:0:1")
        XCTAssertEqual(NativeRemoteBrowser.virtualHost(for: anchor, scopeID: scopeID),
                       label + ".myterm-loopback.invalid")
        let short = NativeRemoteBrowser.anchor(for: URL(string: "http://[::1]:3000/"))
        XCTAssertEqual(NativeRemoteBrowser.virtualHost(for: short, scopeID: scopeID),
                       NativeRemoteBrowser.virtualLabel(scopeID: scopeID, host: "::1") + ".myterm-loopback.invalid")
        XCTAssertNotEqual(label, NativeRemoteBrowser.virtualLabel(scopeID: scopeID, host: "::1"),
                          "The label hashes the host string as written, which the Mac does too")
        // Navigation stays an exact comparison with the pane's own host.
        let browser = NativeRemoteBrowser()
        browser.setAnchor(spelled, scopeID: scopeID)
        XCTAssertTrue(browser.checkHost(spelled))
        XCTAssertFalse(browser.checkHost(try XCTUnwrap(URL(string: "http://[::1]:3000/"))))
    }

    /// Records what WebKit does with a domain cookie on a virtual `.invalid` host, which the cookie
    /// mapping depends on.
    func testWebKitKeepsHostOnlyAndDomainCookiesOnAVirtualHost() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let jar = CompanionBrowserCookies(dataStore: store)
        let host = "1a961ffa086b03a4a16a88aa08a57295.myterm-loopback.invalid"
        let hostOnly = try RemoteBrowserCookie(name: "host-only", value: "1", domain: host, path: "/")
        let domain = try RemoteBrowserCookie(name: "domain", value: "2", domain: "." + host, path: "/")

        await jar.apply([hostOnly, domain])
        let stored = await jar.all()

        XCTAssertEqual(Set(stored.map(\.sortKey)), Set([hostOnly.sortKey, domain.sortKey]),
                       "WebKit returned: \(stored.map(\.sortKey))")
    }
}
