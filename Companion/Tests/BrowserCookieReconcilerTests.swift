import MyTermCore
import XCTest

@testable import MyTermCompanion

final class BrowserCookieReconcilerTests: XCTestCase {
    private func cookie(_ name: String, value: String = "v", domain: String = "example.com") throws
        -> RemoteBrowserCookie
    {
        try RemoteBrowserCookie(name: name, value: value, domain: domain, path: "/")
    }

    func testMacDeletionIsFollowedLocallyOnlyWhenBothSidesHadIt() throws {
        let signedOut = try cookie("session")
        let phoneOnly = try cookie("phone-only")

        let plan = BrowserCookieReconciler.plan(
            local: [signedOut, phoneOnly],
            remote: [],
            baseline: [signedOut.sortKey]
        )

        XCTAssertEqual(plan.deleteLocally.map(\.name), ["session"],
                       "A cookie both sides had, now gone from the Mac, was deleted there")
        XCTAssertEqual(plan.push.map(\.name), ["phone-only"],
                       "A cookie the Mac never had is a sign-in made here, not a deletion")
    }

    func testAnIncompletePullIsNotTreatedAsTheWholeJar() {
        // The reconciler decides what to delete from what the Mac did *not* return, so a pull that
        // stopped partway would make every unfetched cookie look deleted. The caller refuses to
        // reconcile unless the pull says it reached the end, and this pins the flag's default: a
        // pull that returns early must never claim completeness.
        XCTAssertFalse(SceneModel.BrowserCookiePull().isComplete)
        XCTAssertTrue(SceneModel.BrowserCookiePull().cookies.isEmpty)

        var finished = SceneModel.BrowserCookiePull()
        finished.isComplete = true
        XCTAssertTrue(finished.isComplete)
    }

    func testFirstSyncWithNoBaselinePushesLocalCookiesRatherThanDeletingThem() throws {
        let local = try cookie("phone")
        let remote = try cookie("mac")

        let plan = BrowserCookieReconciler.plan(local: [local], remote: [remote], baseline: [])

        XCTAssertTrue(plan.deleteLocally.isEmpty, "Nothing may be deleted without a baseline to justify it")
        XCTAssertEqual(plan.push.map(\.name), ["phone"])
        XCTAssertEqual(plan.applyLocally.map(\.name), ["mac"])
        XCTAssertEqual(plan.baseline, Set([local.sortKey, remote.sortKey]))
        XCTAssertEqual(plan.synced, Set([local, remote]))
    }

    func testMacValueWinsForACookieBothSidesHold() throws {
        let mine = try cookie("session", value: "phone")
        let theirs = try cookie("session", value: "mac")

        let plan = BrowserCookieReconciler.plan(
            local: [mine], remote: [theirs], baseline: [mine.sortKey])

        XCTAssertTrue(plan.deleteLocally.isEmpty)
        XCTAssertTrue(plan.push.isEmpty, "The Mac's snapshot is the newer word at session start")
        XCTAssertEqual(plan.applyLocally.map(\.value), ["mac"])
        XCTAssertEqual(plan.synced, Set([theirs]))
    }

    func testPushCarriesChangedCookiesAndDeletionsFromTheBaseline() throws {
        let kept = try cookie("kept")
        let changed = try cookie("changed", value: "new")
        let previouslyChanged = try cookie("changed", value: "old")
        let goneKey = try RemoteBrowserCookieKey(domain: "example.com", path: "/", name: "gone")

        let outcome = BrowserCookieReconciler.push(
            current: [kept, changed],
            synced: Set([kept, previouslyChanged]),
            baseline: Set([kept.sortKey, previouslyChanged.sortKey, goneKey.sortKey])
        )

        XCTAssertEqual(outcome.changed.map(\.name), ["changed"], "Only what the Mac has not seen")
        XCTAssertEqual(outcome.removed.map(\.name), ["gone"], "Signing out here has to reach the Mac")
    }

    func testPushSendsNothingWhenBothJarsAlreadyAgree() throws {
        let settled = try cookie("session")

        let outcome = BrowserCookieReconciler.push(
            current: [settled], synced: Set([settled]), baseline: Set([settled.sortKey]))

        XCTAssertTrue(outcome.changed.isEmpty)
        XCTAssertTrue(outcome.removed.isEmpty)
    }

    func testSortKeyRoundTripsThroughADeletionKeyIncludingAwkwardPaths() throws {
        let awkward = try RemoteBrowserCookie(
            name: "a", value: "v", domain: "sub.example.com", path: "/a/b-c_d/")
        let restored = BrowserCookieReconciler.key(fromSortKey: awkward.sortKey)

        XCTAssertEqual(restored?.domain, "sub.example.com")
        XCTAssertEqual(restored?.path, "/a/b-c_d/")
        XCTAssertEqual(restored?.name, "a")
        XCTAssertEqual(restored?.sortKey, awkward.sortKey)
    }

    func testAMalformedSortKeyIsRejectedRatherThanDeletingTheWrongCookie() {
        XCTAssertNil(BrowserCookieReconciler.key(fromSortKey: "example.com"))
        XCTAssertNil(BrowserCookieReconciler.key(fromSortKey: "a\u{1F}b\u{1F}c\u{1F}d"))
        XCTAssertNil(BrowserCookieReconciler.key(fromSortKey: "\u{1F}\u{1F}"))
    }

    // MARK: Virtual host cookie mapping

    private static let anchorHost = "localhost"
    private static let virtualHost = "1a961ffa086b03a4a16a88aa08a57295.myterm-loopback.invalid"
    private static let otherVirtual = "ffffffffffffffffffffffffffffffff.myterm-loopback.invalid"
    private let mapper = BrowserCookieDomainMapper(anchorHost: anchorHost, virtualHost: virtualHost)

    func testMacCookiesOnTheAnchorHostAreAppliedUnderTheVirtualHostHostOnly() throws {
        let plain = try cookie("sid", domain: "localhost")
        let dotted = try cookie("dotted", domain: ".localhost")
        let unrelated = try cookie("site", domain: "example.com")

        let mapped = mapper.phoneCookies([plain, dotted, unrelated])

        XCTAssertEqual(mapped.map(\.domain), [Self.virtualHost, "." + Self.virtualHost, "example.com"])
        XCTAssertEqual(mapped.map(\.name), ["sid", "dotted", "site"])
        XCTAssertEqual(mapped.first?.value, plain.value)
    }

    func testTheLeadingDotSurvivesTheMappingInBothDirectionsIncludingKeys() throws {
        let subdomains = BrowserCookieDomainMapper(anchorHost: "app.localhost", virtualHost: Self.virtualHost)
        for domain in [".app.localhost", "app.localhost"] {
            let macCookie = try cookie("sid", domain: domain)
            let phone = subdomains.phoneCookies([macCookie])
            XCTAssertEqual(phone.map(\.domain), [domain.hasPrefix(".") ? "." + Self.virtualHost : Self.virtualHost])
            XCTAssertEqual(subdomains.macCookies(phone), [macCookie])
            XCTAssertEqual(subdomains.macCookies(phone).map(\.sortKey), [macCookie.sortKey])

            let key = RemoteBrowserCookieKey(macCookie)
            XCTAssertEqual(subdomains.macKeys(subdomains.phoneKeys([key])), [key])
        }
    }

    func testAnUnchangedDomainCookiePushesNothingAfterReconcile() throws {
        let subdomains = BrowserCookieDomainMapper(anchorHost: "app.localhost", virtualHost: Self.virtualHost)
        let macCookie = try cookie("sid", domain: ".app.localhost")

        let plan = BrowserCookieReconciler.plan(local: [], remote: [macCookie], baseline: [])
        let onPhone = subdomains.phoneCookies(plan.applyLocally)
        XCTAssertEqual(onPhone.map(\.domain), ["." + Self.virtualHost])

        let outcome = BrowserCookieReconciler.push(
            current: subdomains.macCookies(onPhone), synced: plan.synced, baseline: plan.baseline)
        XCTAssertTrue(outcome.changed.isEmpty, "The same cookie must compare equal after the round trip")
        XCTAssertTrue(outcome.removed.isEmpty, "Its key must not change, or the Mac's cookie would be deleted")
    }

    func testPhoneCookiesOnThisTabsVirtualHostAreSentAsTheAnchorHost() throws {
        let mine = try cookie("sid", domain: Self.virtualHost)
        let site = try cookie("site", domain: "example.com")

        XCTAssertEqual(mapper.macCookies([mine, site]).map(\.domain), ["localhost", "example.com"])
    }

    func testCookiesOnOtherReservedDomainsNeverCrossInEitherDirection() throws {
        let reserved = [Self.otherVirtual, "abc.myterm-local.invalid", "abc.myterm-artifact.invalid",
                        ".abc.myterm-loopback.invalid"]
        let cookies = try reserved.map { try cookie("c", domain: $0) }

        XCTAssertTrue(mapper.macCookies(cookies).isEmpty)
        XCTAssertTrue(mapper.phoneCookies(cookies).isEmpty)
        let keys = cookies.map(RemoteBrowserCookieKey.init)
        XCTAssertTrue(mapper.macKeys(keys).isEmpty)
        XCTAssertTrue(mapper.phoneKeys(keys).isEmpty)
    }

    func testAPublicTabStillNeverPushesVirtualDomains() throws {
        let publicMapper = BrowserCookieDomainMapper(anchorHost: nil, virtualHost: nil)
        let leaked = try cookie("c", domain: Self.virtualHost)
        let site = try cookie("site", domain: "example.com")

        XCTAssertEqual(publicMapper.macCookies([leaked, site]).map(\.name), ["site"])
        XCTAssertEqual(publicMapper.phoneCookies([leaked, site]).map(\.name), ["site"])
    }

    func testDeletionKeysMapBothWaysAndKeepPathAndName() throws {
        let macKey = try RemoteBrowserCookieKey(domain: "localhost", path: "/app", name: "sid")
        let phoneKey = try XCTUnwrap(mapper.phoneKeys([macKey]).first)
        XCTAssertEqual(phoneKey.domain, Self.virtualHost)
        XCTAssertEqual([phoneKey.path, phoneKey.name], ["/app", "sid"])
        XCTAssertEqual(mapper.macKeys([phoneKey]), [macKey])
    }

    func testReconcileThroughTheMapperKeepsTheBaselineInMacForm() throws {
        let macSession = try cookie("sid", value: "mac", domain: "localhost")
        let phoneSession = try cookie("sid", value: "mac", domain: Self.virtualHost)
        let phoneOnly = try cookie("local", domain: Self.virtualHost)
        let otherTab = try cookie("other", domain: Self.otherVirtual)

        let local = mapper.macCookies([phoneSession, phoneOnly, otherTab])
        let plan = BrowserCookieReconciler.plan(
            local: local, remote: mapper.macCookies([macSession]), baseline: [macSession.sortKey])

        XCTAssertEqual(plan.push.map(\.domain), ["localhost"])
        XCTAssertEqual(plan.push.map(\.name), ["local"])
        XCTAssertTrue(plan.baseline.allSatisfy { !$0.contains("myterm-") }, "Baseline keys stay in the Mac's form")
        XCTAssertTrue(plan.deleteLocally.isEmpty)
        XCTAssertEqual(mapper.phoneCookies(plan.applyLocally).map(\.domain), [Self.virtualHost])
    }

    func testMacDeletionRemovesOnlyThisTabsVirtualCookieNotAnotherTabs() throws {
        let macSession = try cookie("sid", domain: "localhost")
        let mine = try cookie("sid", domain: Self.virtualHost)
        let otherTab = try cookie("sid", domain: Self.otherVirtual)

        let plan = BrowserCookieReconciler.plan(
            local: mapper.macCookies([mine, otherTab]), remote: [], baseline: [macSession.sortKey])
        let deletions = mapper.phoneKeys(plan.deleteLocally)

        XCTAssertEqual(deletions.map(\.domain), [Self.virtualHost])
    }

    func testPushThroughTheMapperSendsMacFormCookiesAndDeletions() throws {
        let signedIn = try cookie("sid", value: "new", domain: Self.virtualHost)
        let otherTab = try cookie("other", domain: Self.otherVirtual)
        let goneKey = try RemoteBrowserCookieKey(domain: "localhost", path: "/", name: "gone")

        let outcome = BrowserCookieReconciler.push(
            current: mapper.macCookies([signedIn, otherTab]), synced: [],
            baseline: [goneKey.sortKey])

        XCTAssertEqual(outcome.changed.map(\.domain), ["localhost"])
        XCTAssertEqual(outcome.removed, [goneKey])
    }

    // MARK: Scope across tabs sharing a profile baseline

    func testAPublicTabSyncNeverReadsALocalTabsBaselineKeyAsADeletion() throws {
        let publicMapper = BrowserCookieDomainMapper(anchorHost: nil, virtualHost: nil)
        let localKey = try cookie("sid", domain: "localhost").sortKey
        let lanKey = try cookie("sid", domain: "192.168.1.20").sortKey
        let siteCookie = try cookie("site", domain: "example.com")
        let oldBaseline: Set<String> = [localKey, lanKey, siteCookie.sortKey]

        let plan = BrowserCookieReconciler.plan(
            local: publicMapper.macCookies([siteCookie]), remote: publicMapper.macCookies([siteCookie]),
            baseline: publicMapper.inScope(baseline: oldBaseline))
        XCTAssertTrue(plan.deleteLocally.isEmpty)
        let stored = publicMapper.merged(baseline: plan.baseline, keeping: oldBaseline)
        XCTAssertTrue(stored.isSuperset(of: [localKey, lanKey]), "Keys the tab can't see survive")

        let outcome = BrowserCookieReconciler.push(
            current: publicMapper.macCookies([siteCookie]), synced: [siteCookie],
            baseline: publicMapper.inScope(baseline: oldBaseline))
        XCTAssertTrue(outcome.removed.isEmpty, "No deletion is pushed for a local tab's cookie")
        XCTAssertTrue(publicMapper.merged(baseline: [siteCookie.sortKey], keeping: oldBaseline).contains(localKey))
    }

    func testALocalTabSyncLeavesAnotherLocalHostsKeysAlone() throws {
        let lanKey = try cookie("sid", domain: "192.168.1.20").sortKey
        let mine = try cookie("sid", domain: "localhost")
        let oldBaseline: Set<String> = [lanKey, mine.sortKey]

        let plan = BrowserCookieReconciler.plan(
            local: mapper.macCookies([try cookie("sid", domain: Self.virtualHost)]),
            remote: mapper.macCookies([mine]),
            baseline: mapper.inScope(baseline: oldBaseline))
        XCTAssertTrue(plan.deleteLocally.isEmpty)
        XCTAssertEqual(mapper.merged(baseline: plan.baseline, keeping: oldBaseline), [mine.sortKey, lanKey])

        let outcome = BrowserCookieReconciler.push(
            current: mapper.macCookies([try cookie("sid", domain: Self.virtualHost)]), synced: [mine],
            baseline: mapper.inScope(baseline: oldBaseline))
        XCTAssertTrue(outcome.removed.isEmpty)
        XCTAssertTrue(outcome.changed.isEmpty)
    }

    func testOutOfScopeLocalCookiesAreNeitherPushedNorAppliedToThePhone() throws {
        let lan = try cookie("sid", domain: "192.168.1.20")
        let loopback = try cookie("sid", domain: "127.0.0.1")
        let dotted = try cookie("sid", domain: ".app.localhost")

        for cookies in [[lan, loopback, dotted]] {
            XCTAssertTrue(mapper.macCookies(cookies).isEmpty)
            XCTAssertTrue(mapper.phoneCookies(cookies).isEmpty)
            XCTAssertTrue(mapper.phoneKeys(cookies.map(RemoteBrowserCookieKey.init)).isEmpty)
        }
    }

    func testTheTabsOwnHostKeysStayInScopeAndRealSitesAlwaysDo() throws {
        let own = try cookie("sid", domain: "localhost").sortKey
        let site = try cookie("site", domain: "example.com").sortKey
        let dotted = try cookie("sid", domain: ".localhost").sortKey
        let other = try cookie("sid", domain: "10.0.0.1").sortKey

        XCTAssertEqual(mapper.inScope(baseline: [own, site, dotted, other]), [own, site, dotted])
        XCTAssertEqual(mapper.merged(baseline: [own], keeping: [own, other, site]), [own, other])
    }
}
