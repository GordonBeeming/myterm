import CryptoKit
import Foundation
import MyTermCore
@testable import MyTermPlatform
import MyTermRemote
import Network
import WebKit
import XCTest
@testable import MyTerm

@MainActor
final class RemoteBrowserAddressTests: XCTestCase {
    private let scope = UUID()

    func testWhatOnlyTheServerCanReach() {
        for host in ["localhost", "app.localhost", "127.0.0.1", "127.1", "0x7f.0.0.1", "::1", "[::1]",
                     "10.0.0.4", "192.168.1.9", "fd00::2", "buildbox", "nas.local", "db.internal"] {
            XCTAssertTrue(RemoteLoopback.isOnServer(host), host)
        }
        for host in ["example.com", "www.google.com", RemoteLoopback.virtualHost(for: "localhost", scope: UUID())] {
            XCTAssertFalse(RemoteLoopback.isOnServer(host), host)
        }
    }

    private static let network: RemoteNameResolver = { host in
        host == "nas.corp.example" ? [Data([10, 1, 2, 3])] : [Data([93, 184, 216, 34])]
    }

    private func assertRefused(
        _ load: () async throws -> URL, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await load()
            XCTFail("it was let through", file: file, line: line)
        } catch {}
    }

    /// A name only private DNS answers is the server's, and keeps its name for TLS and `Host`.
    func testAPrivateDNSNameGoesThroughTheServerUnderItsOwnName() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        let addressing = RemoteBrowserAddressing(
            route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
            scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        let wiki = try XCTUnwrap(URL(string: "https://nas.corp.example/wiki"))
        let public_ = try XCTUnwrap(URL(string: "https://example.com/"))

        await assertRefused { try await addressing.loadable(wiki, from: public_, inFrame: false) }
        XCTAssertEqual(route.proxiedNames, [])
        let typed = try await addressing.loadable(wiki, from: nil, inFrame: false)
        XCTAssertEqual(typed, wiki)
        XCTAssertEqual(route.proxiedNames, ["nas.corp.example"])
    }

    /// The proxy is the store's, so a name one tab may reach is barred to the other tabs' public pages.
    func testEveryTabOfAStoreIsToldOfANameOneOfThemReaches() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        func tab() -> RemoteBrowserAddressing {
            RemoteBrowserAddressing(
                route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
                scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        }
        let first = tab(), second = tab()
        let views = [WKWebView(), WKWebView()]
        // The rules go in before the server is reached for, which here fails.
        for (addressing, view) in zip([first, second], views) {
            do { try await addressing.prepare(view) } catch RemoteError.offline {}
        }
        XCTAssertEqual(second.installed, [])

        _ = try await first.loadable(try XCTUnwrap(URL(string: "https://nas.corp.example/")), from: nil, inFrame: false)

        XCTAssertEqual(second.installed, ["nas.corp.example"])
    }

    func testAPublicPageCannotSendATabToTheServersNetwork() async throws {
        let route = RemoteBrowserRoute(identifier: UUID())
        let addressing = RemoteBrowserAddressing(
            route: route, files: RemoteFileSchemeHandler { _, _ in .init { $0.finish(throwing: RemoteError.offline) } },
            scopeID: scope, resolve: Self.network, client: { throw RemoteError.offline }, release: {})
        let local = try XCTUnwrap(URL(string: "http://localhost:3000/callback?code=1"))
        let public_ = try XCTUnwrap(URL(string: "https://example.com/"))
        await assertRefused { try await addressing.loadable(local, from: public_, inFrame: false) }
        let typed = try await addressing.loadable(local, from: nil, inFrame: false)
        XCTAssertEqual(typed.host(), RemoteLoopback.virtualHost(for: "localhost", scope: scope))
        XCTAssertEqual(typed.port, 3000)
        XCTAssertEqual(typed.query(), "code=1")
        XCTAssertEqual(addressing.shown(typed), local)
        for host in ["localhost", "127.0.0.1", "::1", "nas.local", "10.1.2.3", String(repeating: "long", count: 20)] {
            XCTAssertEqual(RemoteLoopback.realHost(RemoteLoopback.virtualHost(for: host, scope: scope)), host)
        }
        // A sign-in elsewhere may send the tab back where it has been.
        let reachedlocal = try await addressing.loadable(local, from: public_, inFrame: false)
        XCTAssertEqual(reachedlocal, typed)
        // Nobody chose to go where a frame goes, so there only the server's own pages may ask.
        await assertRefused { try await addressing.loadable(local, from: public_, inFrame: true) }
        let framed = try await addressing.loadable(local, from: local, inFrame: true)
        XCTAssertEqual(framed, typed)
        let reachedpublic_ = try await addressing.loadable(public_, from: local, inFrame: false)
        XCTAssertEqual(reachedpublic_, public_)
        let file = URL(fileURLWithPath: "/srv/page.html")
        await assertRefused { try await addressing.loadable(file, from: public_, inFrame: false) }
        let served = try await addressing.loadable(file, from: nil, inFrame: false)
        XCTAssertEqual(addressing.shown(served).path, file.path)
    }

    func testAPathIsMadeWholeWithThePanesFolder() throws {
        XCTAssertEqual(try RemoteFiles.absolutePath("src/a.rs", relativeTo: "/srv/app"), "/srv/app/src/a.rs")
        XCTAssertEqual(RemoteFiles.requestPath(try RemoteFiles.absolutePath("~/a.txt", relativeTo: nil)), "~/a.txt")
        XCTAssertThrowsError(try RemoteFiles.absolutePath("a.txt", relativeTo: nil))
    }
}
