import Foundation
import MyTermCore
import MyTermRemote
@preconcurrency import WebKit

@MainActor
final class BrowserStoreSession: NSObject, WKHTTPCookieStoreObserver {
    weak var owner: BrowserSignIns?
    let store: WKHTTPCookieStore
    let profile: UUID
    let serverID: String
    let channel: any BrowserChannel
    let virtual: Bool
    let originScope: UUID
    let storeID: UUID
    var users: [UUID: @MainActor () -> Bool] = [:]
    let baselineDirectory: URL?
    private var storage: BrowserBaselineStore?
    private var baseline = CookieBaseline()
    private var hydrated = false
    private var work: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var dirty = false
    private(set) var publicationFailed = false
    private var stopped = false
    private var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]

    init(owner: BrowserSignIns, store: WKHTTPCookieStore, profile: UUID,
         serverID: String, channel: any BrowserChannel, virtual: Bool, originScope: UUID? = nil,
         storeID: UUID = UUID(), baselineDirectory: URL? = nil) {
        self.baselineDirectory = baselineDirectory
        self.owner = owner
        self.store = store
        self.profile = profile
        self.serverID = serverID
        self.channel = channel
        self.virtual = virtual
        self.originScope = originScope ?? profile
        self.storeID = storeID
        super.init()
        store.add(self)
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                if self.owner?.verified == true { await self.refresh() }
            }
        }
    }

    func invalidate() {
        work?.cancel()
        hydrated = false
        storage = nil
        baseline = CookieBaseline()
        finishWaiting()
    }

    func stop() {
        owner?.recoveries[recoveryID] = nil
        stopped = true
        polling?.cancel()
        store.remove(self)
        invalidate()
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        guard !stopped, owner?.verified == true else { return }
        schedule()
    }

    private func schedule() {
        guard !stopped else { return }
        dirty = true
        guard work == nil else { return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { work = nil; finishWaiting() }
            while dirty && !Task.isCancelled {
                dirty = false
                do {
                    try await sync()
                    publicationFailed = false
                } catch is CancellationError {
                    return
                } catch SharingFailure.disabled {
                    hydrated = false
                    publicationFailed = false
                } catch BrowserMailboxError.expired(let revision) {
                    noteRecovery(.expired(revision))
                } catch let reason as RecoveryReason {
                    noteRecovery(reason)
                } catch {
                    publicationFailed = true
                    owner?.problem = "Sign-ins couldn’t sync. MyTerm will try again while the tab is open."
                }
            }
        }
    }

    func baselineAccount(_ group: BrowserGroup) -> String {
        group.baselineKey(profile: profile) + "|" + storeID.uuidString
    }

    private var recoveryID: String { serverID + "|" + profile.uuidString }

    private func noteRecovery(_ reason: RecoveryReason) {
        guard !stopped else { return }
        publicationFailed = true
        owner?.recoveries[recoveryID] = .init(id: profile, server: serverID, reason: reason)
    }

    /// Publish a small authenticated marker first. Other clients wait until the
    /// device that requested recovery has uploaded its complete local jar.
    func recover(_ reason: RecoveryReason, useShared: Bool = false) async throws {
        guard let owner, let storage, owner.recoveries[recoveryID]?.reason == reason else {
            throw SharingFailure.changed
        }
        let epoch = owner.epoch
        try check(epoch)
        let key = try await channel.browserLayoutKey()
        try check(epoch)
        guard let group = try owner.trust(serverID: serverID, key: key).current(),
              baselineAccount(group) == storage.account else { throw SharingFailure.disabled }
        if useShared {
            guard case .replaced(let revision) = reason else { throw SharingFailure.changed }
            let record = try await channel.browserRead(key: group.key(profile: profile), generation: key.generation)
            guard record.revision == revision, record.generation == key.generation else { throw SharingFailure.changed }
            let clear = try group.open(record.data, profile: profile, revision: revision)
            let snapshot = try JSONDecoder().decode(CookieSnapshot.self, from: clear)
            try snapshot.validate(revision: revision)
            guard snapshot.seed == nil else { throw SharingFailure.changed }
            try check(epoch)
            let local = try await read().0
            try check(epoch)
            baseline = CookieBaseline()
            try baseline.acknowledge(local, revision: revision)
            hydrated = false
            try storage.save(baseline)
            await refresh()
            return
        }
        let expected: UInt64
        switch reason {
        case .expired(let revision), .missingKey(let revision), .interrupted(let revision), .replaced(let revision): expected = revision
        case .missing, .unseeded: expected = 0
        }
        guard expected < UInt64.max else { throw SharingFailure.invalidSnapshot }
        let seed = UUID()
        let marker = try group.seal(JSONEncoder().encode(CookieSnapshot(seed: seed)),
                                    profile: profile, revision: expected + 1)
        let mailbox = group.key(profile: profile)
        baseline.seed = seed
        try storage.save(baseline)
        let written: Bool
        if case .expired = reason {
            written = try await channel.browserReset(key: mailbox, expected: expected, data: marker,
                                                     generation: key.generation)
        } else {
            written = try await channel.browserWrite(key: mailbox, expected: expected, data: marker,
                                                     transient: false, generation: key.generation)
        }
        try check(epoch)
        guard written else { throw SharingFailure.changed }
        baseline = CookieBaseline(seed: seed, revision: expected + 1)
        try storage.save(baseline)
        owner.recoveries[recoveryID] = nil
        await refresh()
    }

    func refresh() async {
        schedule()
        await work?.value
    }

    /// A disconnected server must not hold a local page indefinitely.
    func beforeNavigation() async {
        guard !stopped else { return }
        schedule()
        let token = UUID()
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            self?.waiting.removeValue(forKey: token)?.resume()
        }
        await withCheckedContinuation { waiting[token] = $0 }
        deadline.cancel()
    }

    private func finishWaiting() {
        let current = waiting
        waiting.removeAll()
        for waiter in current.values { waiter.resume() }
    }

    private func check(_ epoch: UUID) throws {
        try Task.checkCancellation()
        guard !stopped, let owner, owner.active, owner.verified, owner.epoch == epoch,
              !users.isEmpty, users.values.allSatisfy({ $0() }) else { throw SharingFailure.disabled }
    }

    private func read() async throws -> (Jar, [String: HTTPCookie], Set<String>) {
        var ignored: Set<String> = []
        let all = await store.allCookies()
        var jar = Jar()
        var actual = [String: HTTPCookie]()
        for raw in all {
            let cookie: Cookie
            do {
                guard let canonical = try Cookie(raw).canonical(profile: originScope, virtual: virtual) else { continue }
                cookie = canonical
            } catch RemoteBrowserCookieError.invalidCookie {
                ignored.insert([raw.domain, raw.path, raw.name].joined(separator: "\u{1F}"))
                continue
            }
            guard jar[cookie.sortKey] == nil else {
                ignored.insert(cookie.sortKey)
                continue
            }
            jar[cookie.sortKey] = cookie
            actual[cookie.sortKey] = raw
        }
        for id in ignored {
            jar[id] = nil
            actual[id] = nil
        }
        return (jar, actual, ignored)
    }

    private func sync() async throws {
        guard let owner else { return }
        let epoch = owner.epoch
        try check(epoch)
        let (local, raw, ignored) = try await read()
        try check(epoch)
        let now = Date()
        if hydrated, let storage {
            let previous = baseline
            baseline.observe(local, now: now)
            baseline.pendingDeletes.subtract(ignored)
            if previous != baseline { try storage.save(baseline) }
        }
        let key = try await channel.browserLayoutKey()
        try check(epoch)
        guard let group = try owner.trust(serverID: serverID, key: key).current() else {
            throw SharingFailure.disabled
        }
        let account = baselineAccount(group)
        if storage?.account != account {
            let directory = try baselineDirectory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true).appendingPathComponent("MyTerm/BrowserSignIns")
            let file = BrowserBaselineStore(secrets: owner.secrets, directory: directory, account: account)
            hydrated = false
            baseline = try file.load()
            storage = file
        }
        let exchange = BrowserExchange(channel: channel, group: group, profile: profile, generation: key.generation)
        let (snapshot, revision) = try await exchange.reconcile(local: local, baseline: baseline, now: now) {
            try self.check(epoch)
        }
        try check(epoch)
        var shared = baseline
        try shared.recordSharedValues(local: local, snapshot: snapshot, revision: revision)
        if shared != baseline {
            try storage?.save(shared)
            baseline = shared
        }
        guard try await channel.browserLayoutKey() == key else { throw SharingFailure.changed }
        try check(epoch)
        let latest = try await read()
        try check(epoch)
        guard latest.0 == local, latest.2 == ignored else {
            try baseline.observeDuringHydration(original: local, latest: latest.0, snapshot: snapshot,
                                                 ignored: ignored.union(latest.2))
            try storage?.save(baseline)
            dirty = true
            return
        }
        try check(epoch)
        let writes = try snapshot.cookies.compactMap { id, cookie -> (String, HTTPCookie)? in
            guard !ignored.contains(id), local[id] != cookie else { return nil }
            // WebKit may shorten a long expiry. Reapplying it on every observer
            // callback can keep a store in a perpetual write loop.
            if let entry = baseline.applied[id], let current = local[id],
               try entry.fingerprint == current.fingerprint(),
               try entry.remoteFingerprint == cookie.fingerprint() { return nil }
            do { return (id, try cookie.localized(profile: originScope, virtual: virtual).httpCookie()) }
            catch RemoteBrowserCookieError.invalidCookie { return nil }
        }
        // A redirect can change a later cookie while WebKit is applying an
        // earlier one. Never overwrite a value that changed since the merge.
        var current = latest
        var observed = baseline
        var skipped = ignored
        for (id, cookie) in raw where snapshot.cookies[id] == nil {
            try check(epoch)
            guard current.0[id] == local[id], !current.2.contains(id) else {
                dirty = true
                continue
            }
            await store.deleteCookie(cookie)
            current = try await read()
        }
        for (id, cookie) in writes {
            try check(epoch)
            guard !current.2.contains(id) else { skipped.insert(id); continue }
            guard current.0[id] == local[id] else {
                try observed.rememberImport(id: id, snapshot: snapshot)
                dirty = true
                continue
            }
            await store.setCookie(cookie)
            current = try await read()
            try check(epoch)
            if current.0[id] != nil && current.0[id] != local[id] {
                try observed.rememberImport(id: id, snapshot: snapshot)
            } else if current.0[id] != snapshot.cookies[id] {
                skipped.insert(id)
            }
        }
        let (actual, _, refused) = try await read()
        try check(epoch)
        var acknowledged = observed
        try acknowledged.afterApplying(snapshot, actual: actual, ignored: skipped.union(refused), revision: revision)
        if acknowledged != baseline { try storage?.save(acknowledged) }
        baseline = acknowledged
        hydrated = true
        owner.recoveries[recoveryID] = nil
        owner.problem = skipped.isEmpty && refused.isEmpty && actual.count == snapshot.cookies.count
            ? nil : "Some website cookies couldn’t be shared. Other sign-ins are still syncing."
    }
}
