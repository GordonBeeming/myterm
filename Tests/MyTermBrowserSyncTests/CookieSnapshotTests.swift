import Foundation
import MyTermCore
import MyTermRemote
import Testing
@testable import MyTermBrowserSync

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func session(_ value: String, host: String = "example.test", expiry: Date? = nil) throws -> Cookie {
    try Cookie(name: "session", value: value, domain: host, path: "/", expiresAt: expiry,
               isSecure: true, isHTTPOnly: true, sameSite: .lax)
}

@Test func signedInProfileHydratesBeforeAbsenceCountsAsSignOut() throws {
    let cookie = try session("fixture")
    let jar = [cookie.sortKey: cookie]
    var baseline = CookieBaseline()
    let snapshot = try CookieSnapshot().merging(local: jar, baseline: baseline, revision: 0, now: now)
    #expect(snapshot.cookies == jar)
    try baseline.acknowledge(jar, revision: 1)
    let restored = try snapshot.merging(local: [:], baseline: baseline, revision: 1, now: now)
    #expect(restored == snapshot)
    baseline.observe([:], now: now)
    let deleted = try restored.merging(local: [:], baseline: baseline, revision: 1, now: now)
    #expect(deleted.cookies.isEmpty)
    #expect(deleted.deletions[cookie.sortKey] == 2)
    let offline = try deleted.merging(local: jar, baseline: baseline, revision: 2, now: now)
    #expect(offline.cookies.isEmpty)
    try baseline.acknowledge([:], revision: 2)
    let fresh = try session("new")
    let login = try deleted.merging(local: [fresh.sortKey: fresh], baseline: baseline, revision: 2, now: now)
    #expect(login.cookies[fresh.sortKey] == fresh)
    #expect(login.deletions.isEmpty)
}

@Test func staleClientsCannotUndoADeletionOrReplaceAnUnseenLogin() throws {
    let first = try session("first")
    let second = try session("second")
    let old = [first.sortKey: first]
    let current = [second.sortKey: second]
    let snapshot = CookieSnapshot(cookies: current)
    var baseline = CookieBaseline()
    #expect(try snapshot.merging(local: old, baseline: baseline, revision: 2, now: now) == snapshot)
    try baseline.acknowledge(old, revision: 1)
    #expect(try snapshot.merging(local: old, baseline: baseline, revision: 2, now: now) == snapshot)
    baseline.observe([:], now: now)
    let signedOut = try snapshot.merging(local: [:], baseline: baseline, revision: 2, now: now)
    #expect(signedOut.cookies.isEmpty)
    #expect(try signedOut.merging(local: current, baseline: baseline, revision: 3, now: now).cookies.isEmpty)
    #expect(throws: SharingFailure.self) {
        try snapshot.merging(local: old, baseline: baseline, revision: 0, now: now)
    }
}

@Test func expiredCookieDoesNotDeleteAReplacement() throws {
    let old = try session("old", expiry: now.addingTimeInterval(-1))
    let current = try session("current")
    var baseline = CookieBaseline()
    try baseline.acknowledge([old.sortKey: old], revision: 1)
    baseline.observe([:], now: now)
    #expect(baseline.pendingDeletes.isEmpty)
    let snapshot = CookieSnapshot(cookies: [current.sortKey: current])
    #expect(try snapshot.merging(local: [:], baseline: baseline, revision: 2, now: now) == snapshot)
}

@Test func proxyCookiesRoundTripOnlyWithinTheirProfile() throws {
    let profile = UUID()
    for host in ["localhost", "127.0.0.1", "192.168.1.1"] {
        let original = try session("private", host: host)
        let alias = try original.localized(profile: profile, virtual: true)
        #expect(alias.domain != host)
        #expect(try alias.canonical(profile: profile, virtual: true) == original)
        #expect(try alias.canonical(profile: UUID(), virtual: true) == nil)
        #expect(try alias.canonical(profile: profile, virtual: false) == nil)
    }
    for host in ["service.internal", "printer.local", "nas"] {
        let named = try session("named", host: host)
        #expect(try named.localized(profile: profile, virtual: true) == named)
    }
    let publicCookie = try session("public", host: ".example.test")
    #expect(try publicCookie.localized(profile: profile, virtual: true) == publicCookie)
}

@Test func localLoginSupersedesExpiredRemoteValue() throws {
    let expired = try session("expired", expiry: now.addingTimeInterval(-60))
    let new = try session("fresh")
    var baseline = CookieBaseline()
    let remote = CookieSnapshot(cookies: [expired.sortKey: expired])
    for _ in 0..<2 {
        let result = try remote.merging(local: [new.sortKey: new], baseline: baseline, revision: 2, now: now)
        #expect(result.cookies[new.sortKey] == new)
        #expect(result.deletions.isEmpty)
        try baseline.acknowledge(remote.cookies, revision: 1)
    }
}

@Test func redirectDuringPublishKeepsNewLoginAndSignOut() throws {
    let anon = try session("anonymous")
    let auth = try session("authenticated")
    let original = [anon.sortKey: anon]
    let snapshot = CookieSnapshot(cookies: original)
    var baseline = CookieBaseline()
    try baseline.recordSharedValues(local: original, snapshot: snapshot, revision: 1)
    let replacement = try snapshot.merging(local: [auth.sortKey: auth], baseline: baseline,
                                           revision: 1, now: now)
    #expect(replacement.cookies[auth.sortKey] == auth)
    baseline.observe([:], now: now)
    let cleared = try snapshot.merging(local: [:], baseline: baseline, revision: 1, now: now)
    #expect(cleared.cookies.isEmpty)
    #expect(cleared.deletions[auth.sortKey] == 2)
}

@Test func redirectsAndDeletesDuringApplyUseTheLastSharedCookie() throws {
    let old = try session("anonymous")
    let auth = try session("signed-in")
    let jar = [old.sortKey: old]
    let snapshot = CookieSnapshot(cookies: jar)
    for local in [[auth.sortKey: auth], Jar()] {
        var baseline = CookieBaseline()
        try baseline.recordSharedValues(local: jar, snapshot: snapshot, revision: 1)
        try baseline.afterApplying(snapshot, actual: local, ignored: [], revision: 1)
        let next = try snapshot.merging(local: local, baseline: baseline, revision: 1, now: now)
        #expect(next.cookies == local)
    }
}

@Test func interruptedWriteDoesNotAcknowledgeUnappliedRemoteDeletion() throws {
    let old = try session("stale")
    let jar = [old.sortKey: old]
    var baseline = CookieBaseline()
    let remote = CookieSnapshot(deletions: [old.sortKey: 3])
    try baseline.recordSharedValues(local: jar, snapshot: remote, revision: 4)
    #expect(baseline.revision == 0)
    #expect(baseline.published == 4)
    #expect(try remote.merging(local: jar, baseline: baseline, revision: 4, now: now).cookies.isEmpty)
}

@Test func publishedSignOutCannotRemoveEitherDevicesNextLogin() throws {
    let initial = try session("initial")
    let recent = try session("recent")
    let old = [initial.sortKey: initial]
    let new = [recent.sortKey: recent]
    var baseline = CookieBaseline()
    try baseline.acknowledge(old, revision: 4)
    baseline.observe([:], now: now)
    let logout = try CookieSnapshot(cookies: old).merging(local: [:], baseline: baseline, revision: 4, now: now)
    try baseline.recordSharedValues(local: [:], snapshot: logout, revision: 5)
    #expect(baseline.pendingDeletes.isEmpty)
    #expect(baseline.applied.isEmpty)
    #expect(try logout.merging(local: new, baseline: baseline, revision: 5, now: now).cookies == new)
    let other = CookieSnapshot(cookies: new)
    #expect(try other.merging(local: [:], baseline: baseline, revision: 6, now: now) == other)
}

@Test func staleFirstJoinNeverRevivesADeletionAfterUnrelatedRevisions() throws {
    let stale = try session("old")
    let remote = CookieSnapshot(deletions: [stale.sortKey: 2])
    let next = try remote.merging(local: [stale.sortKey: stale], baseline: .init(), revision: 514, now: now)
    #expect(next.cookies.isEmpty)
    #expect(next.deletions == remote.deletions)
}

@Test func anEditDuringFirstImportSurvivesTheNextMerge() throws {
    let initial = try session("first")
    let login = try session("signed-in")
    let remote = CookieSnapshot(cookies: [initial.sortKey: initial])
    for actual in [[login.sortKey: login], Jar()] {
        var baseline = CookieBaseline()
        try baseline.rememberImport(id: initial.sortKey, snapshot: remote)
        try baseline.afterApplying(remote, actual: actual, ignored: [], revision: 1)
        let next = try remote.merging(local: actual, baseline: baseline, revision: 1, now: now)
        #expect(next.cookies == actual)
    }
}

@Test func adoptingSharedCopyDoesNotRepublishLocalOnlyCookies() throws {
    let stale = try session("local")
    let local = [stale.sortKey: stale]
    var baseline = CookieBaseline()
    try baseline.acknowledge(local, revision: 1)
    let result = try CookieSnapshot().merging(local: local, baseline: baseline, revision: 1, now: now)
    #expect(result.cookies.isEmpty)
}

@Test func aNewLoginDuringFirstDownloadWinsOverTheOlderSharedCookie() throws {
    let anonymous = try session("old")
    let authenticated = try session("new")
    let remote = CookieSnapshot(cookies: [anonymous.sortKey: anonymous])
    let new = [authenticated.sortKey: authenticated]
    var baseline = CookieBaseline()
    try baseline.observeDuringHydration(original: [:], latest: new, snapshot: remote, ignored: [])
    let result = try remote.merging(local: new, baseline: baseline, revision: 1, now: now)
    #expect(result.cookies == new)
}
