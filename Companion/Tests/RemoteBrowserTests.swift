import XCTest
@testable import MyTermCompanion

@MainActor
final class RemoteBrowserTests: XCTestCase {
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
}
