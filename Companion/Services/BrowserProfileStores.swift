import CryptoKit
import Foundation
import MyTermCore
import WebKit

/// Reads and writes one companion data store's cookie jar. The Mac has its own equivalent; only the
/// `RemoteBrowserCookie` model is shared, because the two platforms cannot share a WebKit wrapper.
@MainActor
struct CompanionBrowserCookies {
    private let cookieStore: WKHTTPCookieStore

    init(dataStore: WKWebsiteDataStore) {
        cookieStore = dataStore.httpCookieStore
    }

    func all() async -> [RemoteBrowserCookie] {
        await allCookies()
            .compactMap { try? RemoteBrowserCookie($0) }
            .filter { !$0.hasExpired() }
    }

    func apply(_ cookies: [RemoteBrowserCookie]) async {
        for cookie in cookies where !cookie.hasExpired() {
            guard let httpCookie = try? cookie.httpCookie() else { continue }
            await withCheckedContinuation { continuation in
                cookieStore.setCookie(httpCookie) { continuation.resume() }
            }
        }
    }

    /// Deletes the named cookies. Matching is on domain, path and name, the triple WebKit replaces on.
    func remove(_ keys: [RemoteBrowserCookieKey]) async {
        guard !keys.isEmpty else { return }
        let wanted = Set(keys.map(\.sortKey))
        for cookie in await allCookies() {
            guard let mapped = try? RemoteBrowserCookie(cookie), wanted.contains(mapped.sortKey) else {
                continue
            }
            await withCheckedContinuation { continuation in
                cookieStore.delete(cookie) { continuation.resume() }
            }
        }
    }

    private func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            cookieStore.getAllCookies { continuation.resume(returning: $0) }
        }
    }
}

/// Works out what each side owes the other, given both jars and what they agreed on last time.
///
/// Deletions need that third input. Seeing a cookie on one side and not the other says nothing on its
/// own: it could be new there or deleted here. The baseline, the keys both sides held at the last
/// successful sync, is what tells the two apart.
enum BrowserCookieReconciler {
    struct Plan: Equatable {
        var deleteLocally: [RemoteBrowserCookieKey] = []
        var applyLocally: [RemoteBrowserCookie] = []
        var push: [RemoteBrowserCookie] = []
        var baseline: Set<String> = []
        /// What both sides are believed to hold once this plan is carried out.
        var synced: Set<RemoteBrowserCookie> = []
    }

    /// First sync of a session, against the Mac's full snapshot.
    static func plan(
        local: [RemoteBrowserCookie],
        remote: [RemoteBrowserCookie],
        baseline: Set<String>
    ) -> Plan {
        let remoteKeys = Set(remote.map(\.sortKey))
        var plan = Plan()

        // In the baseline and still here, but gone from the Mac: the Mac deleted it, so follow suit.
        plan.deleteLocally = local
            .filter { baseline.contains($0.sortKey) && !remoteKeys.contains($0.sortKey) }
            .map(RemoteBrowserCookieKey.init)

        plan.applyLocally = remote

        // Here, unknown to the Mac, and never synced: this device signed in, so send it over. A
        // cookie that is in the baseline but missing from the Mac is a deletion, handled above.
        plan.push = local.filter { !remoteKeys.contains($0.sortKey) && !baseline.contains($0.sortKey) }

        plan.baseline = remoteKeys.union(plan.push.map(\.sortKey))
        plan.synced = Set(remote).union(plan.push)
        return plan
    }

    /// A later push from this device, with no fresh snapshot to compare against.
    static func push(
        current: [RemoteBrowserCookie],
        synced: Set<RemoteBrowserCookie>,
        baseline: Set<String>
    ) -> (changed: [RemoteBrowserCookie], removed: [RemoteBrowserCookieKey]) {
        let currentKeys = Set(current.map(\.sortKey))
        let changed = current.filter { !synced.contains($0) }
        let removed = baseline.subtracting(currentKeys).compactMap(Self.key(fromSortKey:))
        return (changed, removed)
    }

    static func key(fromSortKey sortKey: String) -> RemoteBrowserCookieKey? {
        let parts = sortKey.components(separatedBy: "\u{1F}")
        guard parts.count == 3 else { return nil }
        return try? RemoteBrowserCookieKey(domain: parts[0], path: parts[1], name: parts[2])
    }
}

/// Keeps one persistent website data store per Mac browser profile, so the native-proxy browser holds
/// its cookies across reconnects and tab changes instead of starting over each time.
///
/// Only one live web view may use a given store: `proxyConfigurations` is a property of the data
/// store, not of the web view, so a second view pointing the same store at its own loopback proxy
/// would silently retarget the first one's traffic and break its artifact origin.
///
/// Process-wide rather than per scene, because the thing it guards is process-wide: WebKit gives one
/// data store per identifier for the whole app. The companion supports multiple scenes, so a
/// per-scene cache let two iPad windows hold the same store without either knowing.
@MainActor
final class BrowserProfileStores {
    static let shared = BrowserProfileStores()

    private static let ownershipKey = "browserProfileStoreOwners"
    private static let baselineKey = "browserProfileCookieBaselines"

    private struct Holder {
        let owner: UUID
        /// Flushes the holder's pending cookies and stands down. Awaited before the store changes
        /// hands, so an unsent sign-in is not overwritten by the next holder's snapshot.
        let standDown: () async -> Void
    }

    private var stores: [UUID: WKWebsiteDataStore] = [:]
    private var holders: [UUID: Holder] = [:]
    private var removals: [UUID: Task<Void, Never>] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The companion's own store identifier for a Mac profile. Derived rather than reused verbatim so
    /// two paired Macs stay isolated even if a workspace import leaves them sharing a profile UUID.
    ///
    /// Falls back to the workspace when the host is too old to send a profile identifier. That is
    /// workspace-scoped whatever the Mac's "Browser data" setting says, so it can be a narrower
    /// boundary than the Mac's, but it persists, which is the part that was broken.
    nonisolated static func identifier(hostID: UUID, profileStoreID: UUID?, workspaceID: UUID) -> UUID {
        let key = profileStoreID.map { "profile|\($0.uuidString)" } ?? "workspace|\(workspaceID.uuidString)"
        return derivedUUID(from: "myterm-companion|browser-data-profile|\(hostID.uuidString)|\(key)")
    }

    /// Hands the store to `owner`, a token identifying one live web view rather than its route: the
    /// same tab can be open in two scenes, so a route cannot tell two holders apart.
    ///
    /// Any current holder is asked to stand down first, and that is awaited, so its pending cookies
    /// reach the Mac before this caller pulls the snapshot it will apply.
    func acquire(
        identifier: UUID,
        owner: UUID,
        hostID: UUID,
        standDown: @escaping () async -> Void
    ) async -> WKWebsiteDataStore {
        while true {
            if let removal = removals[identifier] {
                await removal.value
                continue
            }
            guard let previous = holders[identifier], previous.owner != owner else { break }
            holders.removeValue(forKey: identifier)
            await previous.standDown()
        }

        let store = stores[identifier] ?? WKWebsiteDataStore(forIdentifier: identifier)
        stores[identifier] = store
        recordOwnership(identifier: identifier, hostID: hostID)
        holders[identifier] = Holder(owner: owner, standDown: standDown)
        return store
    }

    func release(identifier: UUID, owner: UUID) {
        guard holders[identifier]?.owner == owner else { return }
        holders.removeValue(forKey: identifier)
        stores[identifier]?.proxyConfigurations = []
    }

    func store(identifier: UUID) -> WKWebsiteDataStore? { stores[identifier] }

    func baseline(identifier: UUID) -> Set<String> {
        let stored = defaults.dictionary(forKey: Self.baselineKey) as? [String: [String]] ?? [:]
        return Set(stored[identifier.uuidString] ?? [])
    }

    func setBaseline(_ keys: Set<String>, identifier: UUID) {
        var stored = defaults.dictionary(forKey: Self.baselineKey) as? [String: [String]] ?? [:]
        if keys.isEmpty {
            stored.removeValue(forKey: identifier.uuidString)
        } else {
            stored[identifier.uuidString] = Array(keys)
        }
        defaults.set(stored, forKey: Self.baselineKey)
    }

    /// Forgets a Mac's jars when the host is removed, so a device that is no longer paired leaves no
    /// sign-ins on the phone. The identifier-to-host map is stored rather than kept in memory because
    /// a pairing is often removed in a launch where no browser tab was ever opened, and an in-memory
    /// map would be empty exactly then. The identifiers are derived hashes, not secrets.
    func removeStores(hostID: UUID) async {
        let identifiers = ownership.compactMap { key, value -> UUID? in
            // Owned profile IDs are derived UUIDv5 values. WebKit throws an Objective-C
            // exception for an invalid identifier, so keep corrupt defaults out of its API.
            guard value == hostID.uuidString, let identifier = UUID(uuidString: key),
                  identifier.uuid.6 & 0xf0 == 0x50 else { return nil }
            return identifier
        }
        for identifier in identifiers {
            if let removal = removals[identifier] {
                await removal.value
                continue
            }
            let removal = Task { @MainActor in
                defer { removals.removeValue(forKey: identifier) }
                await clearStore(identifier: identifier, hostID: hostID)
            }
            removals[identifier] = removal
            await removal.value
        }
    }

    private func clearStore(identifier: UUID, hostID: UUID) async {
        guard ownership[identifier.uuidString] == hostID.uuidString else { return }
        if let holder = holders.removeValue(forKey: identifier) {
            await holder.standDown()
        }
        // The static deletion API can crash inside WebKit when called before a web view has
        // initialized it on iOS 27. Clear the site's data through its store instead.
        let store = stores[identifier] ?? WKWebsiteDataStore(forIdentifier: identifier)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        stores.removeValue(forKey: identifier)
        setBaseline([], identifier: identifier)
        var owners = ownership
        owners.removeValue(forKey: identifier.uuidString)
        defaults.set(owners, forKey: Self.ownershipKey)
    }

    /// Clears browser data left by interrupted removal after the saved host catalog is loaded.
    func removeStoresForUnknownHosts(keeping hostIDs: Set<UUID>) async {
        let known = Set(hostIDs.map(\.uuidString))
        let orphans = Set(ownership.values).subtracting(known)
        for orphan in orphans {
            guard let hostID = UUID(uuidString: orphan) else { continue }
            await removeStores(hostID: hostID)
        }
    }

    private var ownership: [String: String] {
        defaults.dictionary(forKey: Self.ownershipKey) as? [String: String] ?? [:]
    }

    private func recordOwnership(identifier: UUID, hostID: UUID) {
        var owners = ownership
        guard owners[identifier.uuidString] != hostID.uuidString else { return }
        owners[identifier.uuidString] = hostID.uuidString
        defaults.set(owners, forKey: Self.ownershipKey)
    }

    /// Same shape as the Mac's `BrowserDataProfileResolver`, so both sides read as one scheme: a
    /// SHA-256 digest trimmed to 16 bytes with the version and variant bits set for a v5 UUID.
    nonisolated private static func derivedUUID(from namespace: String) -> UUID {
        let digest = Array(SHA256.hash(data: Data(namespace.utf8)))
        let bytes = digest.prefix(16).enumerated().map { index, byte -> UInt8 in
            switch index {
            case 6: return (byte & 0x0F) | 0x50
            case 8: return (byte & 0x3F) | 0x80
            default: return byte
            }
        }
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

/// Translates one tab's cookies between the phone's virtual domain and the Mac's real host.
///
/// A local tab loads its pages from a name WebKit will proxy, so the phone stores that tab's cookies
/// under it. The Mac knows them under the pane's real host, so every cookie crossing the link is
/// renamed on the way, and the baseline and deletion keys stay in the Mac's form. Domains reserved for
/// virtual hosts never cross the link in either direction, and neither does a cookie on a local host
/// other than this tab's own, so one tab can't push or delete another tab's cookies.
///
/// The baseline is shared by every tab on a profile, so it can hold keys this tab can't see. Those
/// are out of scope: they are left out of planning, so their absence is never read as a deletion,
/// and kept when the new baseline is written.
struct BrowserCookieDomainMapper: Equatable {
    static let reservedSuffixes = [".myterm-loopback.invalid", ".myterm-local.invalid", ".myterm-artifact.invalid"]

    /// The pane's own host, as the Mac knows it. Nil for a tab on a public site.
    let anchorHost: String?
    /// This tab's virtual domain on the phone. Nil for a tab on a public site.
    let virtualHost: String?

    private static func normalized(_ domain: String) -> String {
        domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func isReserved(_ domain: String) -> Bool {
        let value = normalized(domain)
        return reservedSuffixes.contains { value.hasSuffix($0) }
    }

    /// Reserved for another virtual host, or a local host that isn't this tab's own: something this
    /// tab's phone jar can never use and must never act on.
    private func isOutOfScope(_ domain: String) -> Bool {
        if Self.isReserved(domain) { return true }
        let value = Self.normalized(domain)
        return NativeRemoteBrowser.hostKind(value) != .name && value != anchorHost
    }

    /// A cookie's domain on the Mac side: this tab's virtual domain becomes the real host, keeping
    /// a leading dot. The dot decides whether subdomains share the cookie, and it is part of the
    /// cookie's key, so dropping it would delete one cookie and create another.
    /// Nil when the domain is out of scope for this tab.
    private func macDomain(_ domain: String) -> String? {
        if let virtualHost, let anchorHost, Self.normalized(domain) == virtualHost {
            return (domain.hasPrefix(".") ? "." : "") + anchorHost
        }
        return isOutOfScope(domain) ? nil : domain
    }

    /// A cookie's domain on the phone side: the real host becomes this tab's virtual domain, with the
    /// same leading dot.
    private func phoneDomain(_ domain: String) -> String? {
        if let anchorHost, let virtualHost, Self.normalized(domain) == anchorHost {
            return (domain.hasPrefix(".") ? "." : "") + virtualHost
        }
        return isOutOfScope(domain) ? nil : domain
    }

    /// A cookie that can't be rebuilt after renaming (an over-long domain) is dropped, as an
    /// unreadable cookie already is when the jar is read.
    private func rebuilt(_ cookie: RemoteBrowserCookie, domain: String) -> RemoteBrowserCookie? {
        guard domain != cookie.domain else { return cookie }
        return try? RemoteBrowserCookie(
            name: cookie.name, value: cookie.value, domain: domain, path: cookie.path,
            expiresAt: cookie.expiresAt, isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly,
            sameSite: cookie.sameSite)
    }

    /// Phone jar to Mac: what this device may push, and what reconciliation may compare or delete.
    func macCookies(_ cookies: [RemoteBrowserCookie]) -> [RemoteBrowserCookie] {
        cookies.compactMap { cookie in macDomain(cookie.domain).flatMap { rebuilt(cookie, domain: $0) } }
    }

    /// Mac cookies to what the phone's jar should hold.
    func phoneCookies(_ cookies: [RemoteBrowserCookie]) -> [RemoteBrowserCookie] {
        cookies.compactMap { cookie in phoneDomain(cookie.domain).flatMap { rebuilt(cookie, domain: $0) } }
    }

    /// Mac-form deletion keys to the phone's keys. Keys on a reserved domain are dropped.
    func phoneKeys(_ keys: [RemoteBrowserCookieKey]) -> [RemoteBrowserCookieKey] {
        keys.compactMap { key in
            guard let domain = phoneDomain(key.domain) else { return nil }
            return try? RemoteBrowserCookieKey(domain: domain, path: key.path, name: key.name)
        }
    }

    /// Phone-form keys to the Mac's keys. Keys on another tab's reserved domain are dropped.
    func macKeys(_ keys: [RemoteBrowserCookieKey]) -> [RemoteBrowserCookieKey] {
        keys.compactMap { key in
            guard let domain = macDomain(key.domain) else { return nil }
            return try? RemoteBrowserCookieKey(domain: domain, path: key.path, name: key.name)
        }
    }

    private func domain(ofSortKey sortKey: String) -> String {
        sortKey.components(separatedBy: "\u{1F}").first ?? sortKey
    }

    /// The baseline keys this tab may plan against.
    func inScope(baseline: Set<String>) -> Set<String> {
        baseline.filter { !isOutOfScope(domain(ofSortKey: $0)) }
    }

    /// The baseline to store after a sync: what this tab planned, plus the keys it couldn't see.
    func merged(baseline planned: Set<String>, keeping old: Set<String>) -> Set<String> {
        planned.union(old.filter { isOutOfScope(domain(ofSortKey: $0)) })
    }
}
