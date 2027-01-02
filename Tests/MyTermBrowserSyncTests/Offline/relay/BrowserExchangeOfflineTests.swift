import Foundation
import MyTermCore
import MyTermRemote
import WebKit
import XCTest
@testable import MyTermBrowserSync

private final class TestSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { lock.withLock { values[account] = nil } }
}

private actor TestMailbox: BrowserChannel {
    var records: [String: BrowserMailboxValue] = [:]
    var keys: [AccountLayoutKey]
    init(key: AccountLayoutKey) { keys = [key] }
    func rotate(_ key: AccountLayoutKey) { keys.insert(key, at: 0) }
    func browserLayoutKey() -> AccountLayoutKey { keys[0] }
    func layoutKey(generation: UInt32?) -> AccountLayoutKey? {
        keys.prefix(9).first { $0.generation == generation }
    }
    func browserRead(key: String, generation: UInt32) throws -> BrowserMailboxValue {
        guard generation == keys[0].generation else { throw SharingFailure.stale }
        return records[key] ?? BrowserMailboxValue(revision: 0, data: Data(), generation: generation)
    }
    func browserReset(key: String, expected: UInt64, data: Data, generation: UInt32) throws -> Bool {
        try browserWrite(key: key, expected: expected, data: data, transient: false, generation: generation)
    }
    func browserWrite(key: String, expected: UInt64, data: Data, transient: Bool,
                      generation: UInt32) throws -> Bool {
        guard try browserRead(key: key, generation: generation).revision == expected else { return false }
        records[key] = BrowserMailboxValue(revision: expected + 1, data: data, generation: generation)
        return true
    }
}

@MainActor
final class BrowserExchangeOfflineTests: XCTestCase {
    func testVerifiedStoresShareBeforeNavigationAndKeepSignOutThroughRotation() async throws {
        let key = try AccountLayoutKey(generation: 1, key: Data(repeating: 10, count: 32))
        let server = TestMailbox(key: key)
        let account = UUID()
        let anchor = String(repeating: "a", count: 64)
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let secrets = TestSecrets()
        let profile = UUID()
        let serverID = String(repeating: "b", count: 64)
        func trust(_ id: String, _ layout: AccountLayoutKey) -> BrowserTrust {
            BrowserTrust(anchor: anchor, accountID: account, serverID: serverID, clientID: id,
                         relay: relay, layoutKey: layout, secrets: secrets)
        }
        let mac = trust("mac", key)
        let pad = trust("pad", key)
        let codes = AsyncStream<String>.makeStream()
        let offering = Task { try await mac.offer(mailbox: server) {
            codes.continuation.yield($0)
        } }
        defer { offering.cancel() }
        var iterator = codes.stream.makeAsyncIterator()
        guard let code = await iterator.next() else { return XCTFail("Missing verification code") }
        _ = try await pad.join(code: code, mailbox: server)
        let first = try await offering.value
        let cookie = try Cookie(name: "session", value: "fixture-sign-in", domain: "example.test", path: "/",
                                isSecure: true, isHTTPOnly: true)
        let local = [cookie.sortKey: cookie]
        let session = BrowserExchange(channel: server, group: first, profile: profile, generation: 1)
        let (_, revision) = try await session.reconcile(local: local, baseline: .init(), now: Date()) {}
        var stale = CookieBaseline()
        try stale.acknowledge(local, revision: revision)
        let record = try await server.browserRead(key: first.key(profile: profile), generation: 1)
        XCTAssertNil(record.data.range(of: Data(cookie.value.utf8)))
        let owner = BrowserSignIns(anchor: anchor, accountID: account, clientID: "pad",
                                    relay: relay, secrets: secrets)
        let store = WKWebsiteDataStore.nonPersistent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let observer = BrowserStoreSession(owner: owner, store: store.httpCookieStore, profile: profile,
                                           serverID: serverID, channel: server, virtual: true,
                                           baselineDirectory: directory)
        defer { observer.stop() }
        let legacy = BrowserStoreSession(owner: owner, store: WKWebsiteDataStore.nonPersistent().httpCookieStore,
                                         profile: profile, serverID: serverID, channel: server,
                                         virtual: true, baselineDirectory: directory)
        XCTAssertNotEqual(legacy.baselineAccount(first), observer.baselineAccount(first))
        legacy.stop()
        let token = UUID()
        observer.users[token] = { false }
        await observer.refresh()
        let denied = await store.httpCookieStore.allCookies()
        XCTAssertTrue(denied.isEmpty)
        observer.users[token] = { true }
        await observer.beforeNavigation()
        let received = await store.httpCookieStore.allCookies()
        XCTAssertEqual(received.first?.value, cookie.value)
        XCTAssertEqual(received.first?.isHTTPOnly, true)
        XCTAssertEqual(received.first?.isSecure, true)
        let macOwner = BrowserSignIns(anchor: anchor, accountID: account, clientID: "mac",
                                       relay: relay, secrets: secrets)
        let macStore = WKWebsiteDataStore.nonPersistent()
        let macSession = BrowserStoreSession(owner: macOwner, store: macStore.httpCookieStore, profile: profile,
                                             serverID: serverID, channel: server, virtual: false,
                                             baselineDirectory: directory.appendingPathComponent("mac"))
        defer { macSession.stop() }
        macSession.users[UUID()] = { true }
        await macSession.refresh()
        let replacement = try Cookie(name: "session", value: "renewed", domain: "example.test", path: "/",
                                     isSecure: true, isHTTPOnly: true)
        await store.httpCookieStore.setCookie(try replacement.httpCookie())
        await observer.refresh()
        await macSession.refresh()
        let renewed = await macStore.httpCookieStore.allCookies()
        XCTAssertEqual(renewed.first?.value, replacement.value)
        await macStore.httpCookieStore.deleteCookie(try XCTUnwrap(renewed.first))
        await macSession.refresh()
        await observer.refresh()
        let afterSignOut = await store.httpCookieStore.allCookies()
        XCTAssertTrue(afterSignOut.isEmpty)
        macSession.stop()
        observer.stop()
        macOwner.stop()
        XCTAssertNotNil(try mac.current())
        let next = try AccountLayoutKey(generation: 2, key: Data(repeating: 20, count: 32))
        await server.rotate(next)
        let rotated = BrowserExchange(channel: server, group: try XCTUnwrap(trust("mac", next).current()),
                                      profile: profile, generation: 2)
        let (result, _) = try await rotated.reconcile(local: local, baseline: stale, now: Date()) {}
        XCTAssertTrue(result.cookies.isEmpty)
        XCTAssertNotNil(result.deletions[cookie.sortKey])
    }
}
