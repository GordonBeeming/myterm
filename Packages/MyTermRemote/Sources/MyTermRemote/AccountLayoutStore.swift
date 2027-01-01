import CryptoKit
import Foundation
import os

/// The relay's side of the account state, so the store can be tested without a relay.
protocol AccountStateStorage: Sendable {
    /// nil when the account has no stored state.
    func read() async throws -> (revision: Int64, ciphertext: Data)?
    /// Throws `RemoteError.server(status: 409)` when the revision has moved on.
    func write(expectedRevision: Int64, ciphertext: Data) async throws -> Int64
}

private struct RelayStateStorage: AccountStateStorage {
    let account: CloudflareRelayAccount
    let endpointKey: CloudflareRelayEndpointKey
    let relay: CloudflareRelayClient

    func read() async throws -> (revision: Int64, ciphertext: Data)? {
        do {
            let state = try await relay.readCurrentState(account: account, key: endpointKey)
            return (state.revision, state.ciphertext)
        } catch RemoteError.server(status: 404) {
            return nil
        }
    }

    func write(expectedRevision: Int64, ciphertext: Data) async throws -> Int64 {
        try await relay.writeCurrentState(account: account, key: endpointKey,
                                          expectedRevision: expectedRevision, ciphertext: ciphertext)
    }
}

/// The account's workspaces on this device: the relay's copy, the cached one and edits not yet sent.
public actor AccountLayoutStore {
    public enum Status: Equatable, Sendable {
        /// Nothing has been asked of the relay yet.
        case loading
        /// The account has no stored workspaces yet.
        case empty
        case synced
        /// The relay cannot be reached. `pendingEdits` are kept and sent later.
        case offline(pendingEdits: Bool)
        /// The stored copy uses a key this device does not hold.
        case needsKey(generation: UInt32)
        /// Written by a newer MyTerm; shown, never written.
        case readOnly
        case undecryptable
        /// The account no longer accepts this device.
        case signedOut
        case failed(String)
    }

    /// Returns the newest layout key this device holds, or nil when it has none yet.
    public typealias KeyProvider = @Sendable () async throws -> AccountLayoutKey?

    /// Returns the key of one generation, usually by asking a server for an earlier one.
    public typealias GenerationKeyProvider = @Sendable (UInt32) async throws -> AccountLayoutKey?

    public static let refreshInterval = Duration.seconds(15)
    private static let maximumAttempts = 6

    private struct Cache: Codable {
        var account: String
        var revision: Int64
        /// Of the ciphertext at `revision`: a relay that went back can reuse the number.
        var digest: Data?
        /// The copy last agreed with the relay, which unsent edits are measured against.
        var base: AccountLayout?
        var local: AccountLayout?
        /// Histories this device has already followed; meeting one again means the relay went back.
        var lineages: [String]?
        /// Edits that were still unsent when a newer MyTerm's copy arrived, which cannot be
        /// written into. Kept until the layout can be written again.
        var held: Held?

        mutating func remember(_ lineage: String?) {
            guard let lineage, lineages?.contains(lineage) != true else { return }
            lineages = Array(((lineages ?? []) + [lineage]).suffix(AccountLayoutStore.rememberedLineages))
        }
    }

    private static let rememberedLineages = 32

    private struct Held: Codable {
        var base: AccountLayout
        var local: AccountLayout
    }

    private let anchor: String
    private let storage: any AccountStateStorage
    private let keyProvider: KeyProvider
    private let olderKeyProvider: GenerationKeyProvider?
    private let cacheFile: URL
    private let interval: Duration
    private var cache: Cache
    /// Earlier keys, so a copy not yet re-sealed after a rotation can still be read.
    private var keys: [UInt32: AccountLayoutKey] = [:]
    private var syncTail: Task<Void, Never>?
    private var refreshLoop: Task<Void, Never>?
    private var updateContinuations: [UUID: AsyncStream<AccountLayout>.Continuation] = [:]
    private var statusContinuations: [UUID: AsyncStream<Status>.Continuation] = [:]

    /// nil until a copy has been read from the relay or the cache.
    public var current: AccountLayout? { cache.local }
    /// The revision last read from or written to the relay.
    public var revision: Int64 { cache.revision }
    public private(set) var status: Status = .loading
    /// Whether something changed here has not reached the relay, so that forgetting this store's
    /// cache would lose it.
    public var hasUnsentEdits: Bool { pending }

    /// - Parameter cache: a file this store owns, holding the last good copy and unsent edits.
    /// - Parameter keyForGeneration: asked when the stored copy needs a key `key` does not give,
    ///   which after a rotation is how this device reads the copy and seals it again.
    public init(account: CloudflareRelayAccount, endpointKey: CloudflareRelayEndpointKey,
                relay: CloudflareRelayClient, key: @escaping KeyProvider, cache: URL,
                keyForGeneration: GenerationKeyProvider? = nil) {
        self.init(anchor: account.anchor,
                  storage: RelayStateStorage(account: account, endpointKey: endpointKey, relay: relay),
                  key: key, cache: cache, keyForGeneration: keyForGeneration)
    }

    init(anchor: String, storage: any AccountStateStorage, key: @escaping KeyProvider, cache: URL,
         interval: Duration = AccountLayoutStore.refreshInterval,
         keyForGeneration: GenerationKeyProvider? = nil) {
        self.anchor = anchor
        self.storage = storage
        keyProvider = key
        olderKeyProvider = keyForGeneration
        cacheFile = cache
        self.interval = interval
        self.cache = Self.load(cache, anchor: anchor)
    }

    deinit {
        refreshLoop?.cancel()
        for continuation in updateContinuations.values { continuation.finish() }
        for continuation in statusContinuations.values { continuation.finish() }
    }

    /// Starts with the current layout when there is one.
    public var updates: AsyncStream<AccountLayout> {
        let (stream, continuation) = AsyncStream<AccountLayout>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        updateContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forget(update: id) } }
        if let current { continuation.yield(current) }
        return stream
    }

    public var statusUpdates: AsyncStream<Status> {
        let (stream, continuation) = AsyncStream<Status>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        statusContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forget(status: id) } }
        continuation.yield(status)
        return stream
    }

    private func forget(update id: UUID) { updateContinuations[id] = nil }
    private func forget(status id: UUID) { statusContinuations[id] = nil }

    /// Applies the change here at once and sends it when the relay can be reached. Throws, leaving
    /// everything unchanged, when the layout is read-only, not loaded or too large.
    public func edit(_ change: @Sendable (inout AccountLayout) throws -> Void) async throws {
        switch status {
        case .readOnly: throw AccountError.layoutReadOnly
        case .undecryptable: throw AccountError.layoutUndecryptable
        default: break
        }
        guard let before = cache.local else { throw AccountError.layoutNotLoaded }
        guard !before.isReadOnly else { throw AccountError.layoutReadOnly }
        var layout = before
        try change(&layout)
        layout.lineage = before.lineage
        guard layout != before else { return }
        try AccountLayoutSeal.checkSize(layout)
        var next = cache
        next.local = layout
        try persist(next)
        publish(layout)
        enqueueSync()
    }

    /// Reads the relay's copy and sends unsent edits. Failures are reported through `status` and
    /// also thrown.
    public func refresh() async throws {
        await enqueueSync().value
        switch status {
        case .offline: throw RemoteError.offline
        case .signedOut: throw RemoteError.authenticationRevoked
        case .needsKey(let generation): throw AccountError.layoutKeyNeeded(generation: generation)
        case .readOnly: throw AccountError.layoutReadOnly
        case .undecryptable: throw AccountError.layoutUndecryptable
        case .failed(let reason): throw AccountError.refused(reason)
        case .loading, .empty, .synced: return
        }
    }

    /// While active the store refreshes every `refreshInterval`.
    public func setActive(_ active: Bool) {
        guard active else {
            refreshLoop?.cancel()
            refreshLoop = nil
            return
        }
        guard refreshLoop == nil else { return }
        let interval = interval
        refreshLoop = Task { [weak self] in
            while !Task.isCancelled {
                guard let sync = await self?.enqueueSync() else { return }
                await sync.value
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    public func remoteChanged(revision: Int64) async {
        guard revision != cache.revision else { return }
        await enqueueSync().value
    }

    public func close() {
        setActive(false)
        for continuation in updateContinuations.values { continuation.finish() }
        for continuation in statusContinuations.values { continuation.finish() }
        updateContinuations.removeAll()
        statusContinuations.removeAll()
    }

    // MARK: Sync

    /// One sync at a time, in the order asked for.
    @discardableResult
    private func enqueueSync() -> Task<Void, Never> {
        let previous = syncTail
        let task = Task { [weak self] in
            await previous?.value
            await self?.sync()
        }
        syncTail = task
        return task
    }

    private func sync() async {
        do {
            for _ in 0..<Self.maximumAttempts {
                if try await syncOnce() { return }
            }
            report(.failed("The workspaces kept changing while being saved. MyTerm will try again."))
        } catch let error as AccountError {
            switch error {
            case .layoutKeyNeeded(let generation): report(.needsKey(generation: generation))
            case .layoutReadOnly: report(.readOnly)
            case .layoutUndecryptable: report(.undecryptable)
            default: report(.failed(error.localizedDescription))
            }
        } catch RemoteError.authenticationRequired, RemoteError.authenticationRevoked,
                RemoteError.server(status: 403) {
            report(.signedOut)
        } catch is URLError {
            report(.offline(pendingEdits: pending))
        } catch let error as RemoteError where RelayTerminalTLS.isTransportClose(error) {
            report(.offline(pendingEdits: pending))
        } catch {
            report(.failed(error.localizedDescription))
        }
    }

    private var pending: Bool { cache.held != nil || unsentEdits != nil }

    private var unsentEdits: AccountLayout? {
        guard let local = cache.local, local != cache.base, local != AccountLayout() else { return nil }
        return local
    }

    /// Returns false when another writer got in first and the whole exchange must be repeated.
    private func syncOnce() async throws -> Bool {
        if let key = try await keyProvider() { keys[key.generation] = key }
        let stored = try await storage.read()
        var storedGeneration: UInt32?
        /// The stored copy does not carry the revision it sits at, so it is written again.
        var displaced = false
        if let stored {
            let header = try AccountLayoutSeal.header(of: stored.ciphertext)
            storedGeneration = header.generation
            displaced = header.revision != stored.revision
            let digest = Data(SHA256.hash(data: stored.ciphertext))
            if stored.revision != cache.revision || digest != cache.digest || cache.base == nil {
                if keys[header.generation] == nil, let fetched = try await olderKeyProvider?(header.generation),
                   fetched.generation == header.generation {
                    keys[fetched.generation] = fetched
                }
                guard let key = keys[header.generation] else {
                    throw AccountError.layoutKeyNeeded(generation: header.generation)
                }
                let remote = try AccountLayoutSeal.open(stored.ciphertext, key: key, anchor: anchor)
                // Only a copy written after the cached one, in the same history, says anything
                // about what was deleted. Against anything else nothing counts as deleted.
                let wentBack = displaced || (cache.revision != 0 && stored.revision <= cache.revision)
                let follows = !wentBack && (cache.base == nil || remote.lineage == cache.base?.lineage)
                // A history not met before is another device's recovery, and is joined rather than
                // replaced, so devices recovering together settle on one.
                let met = remote.lineage.map { cache.lineages?.contains($0) == true } ?? false
                let recovering = displaced || (met && (wentBack || remote.lineage != cache.base?.lineage))
                var next = cache
                next.revision = stored.revision
                next.digest = digest
                next.base = remote
                next.remember(remote.lineage)
                if remote.isReadOnly {
                    if wentBack, cache.local != nil { throw AccountError.layoutReadOnly }
                    if let unsent = unsentEdits, !unsent.isReadOnly, next.held == nil {
                        next.held = Held(base: cache.base ?? AccountLayout(), local: unsent)
                    }
                    next.local = remote
                } else {
                    if let local = cache.local, !follows || local != cache.base {
                        let base = follows ? cache.base ?? AccountLayout() : AccountLayout()
                        next.local = AccountLayout.merge(base: base, local: local, remote: remote)
                    } else {
                        next.local = remote
                    }
                    if recovering { next.local?.lineage = UUID().uuidString }
                }
                try persist(next)
                publish(next.local)
            }
        } else if cache.revision != 0 {
            // The account no longer stores anything; what is cached becomes the first copy again.
            var next = cache
            next.revision = 0
            next.digest = nil
            next.base = nil
            next.local?.lineage = UUID().uuidString
            try persist(next)
        }

        // Checked on every pass: an update of this app can make the cached copy writable without
        // the relay's copy changing.
        if let held = cache.held, let local = cache.local, !local.isReadOnly {
            var next = cache
            // In another history nothing counts as deleted.
            let base = held.base.lineage == cache.base?.lineage ? held.base : AccountLayout()
            next.local = AccountLayout.merge(base: base, local: held.local, remote: local)
            next.held = nil
            try persist(next)
            publish(next.local)
        }

        guard let layout = cache.local else {
            var next = cache
            next.local = AccountLayout()
            try persist(next)
            publish(next.local)
            report(.empty)
            return true
        }
        if layout.isReadOnly {
            report(.readOnly)
            return true
        }
        let newest = keys.keys.max()
        let rotated = storedGeneration.map { stored in newest.map { $0 > stored } ?? false } ?? false
        // A first copy is only written once there is something in it.
        let unsent = stored == nil ? layout != AccountLayout() : layout != cache.base
        let renamed = stored != nil && layout.lineage != cache.base?.lineage
        guard unsent || rotated || displaced || renamed else {
            report(stored == nil ? .empty : .synced)
            return true
        }
        guard let newest, let key = keys[newest], storedGeneration.map({ newest >= $0 }) ?? true else {
            throw AccountError.layoutKeyNeeded(generation: storedGeneration ?? 1)
        }
        var writing = layout
        if writing.lineage == nil { writing.lineage = UUID().uuidString }
        let sealed = try AccountLayoutSeal.seal(writing, key: key, anchor: anchor,
                                                revision: cache.revision + 1)
        let written: Int64
        do {
            written = try await storage.write(expectedRevision: cache.revision, ciphertext: sealed)
        } catch RemoteError.server(status: 409) {
            return false
        }
        var next = cache
        next.revision = written
        next.digest = Data(SHA256.hash(data: sealed))
        next.base = writing
        next.local?.lineage = writing.lineage
        next.remember(writing.lineage)
        try persist(next)
        // An edit made while the write was in flight goes out on the next pass.
        guard cache.local == layout else { return false }
        report(.synced)
        return true
    }

    private func report(_ next: Status) {
        guard status != next else { return }
        status = next
        for continuation in statusContinuations.values { continuation.yield(next) }
    }

    private func publish(_ layout: AccountLayout?) {
        guard let layout else { return }
        for continuation in updateContinuations.values { continuation.yield(layout) }
    }

    // MARK: Cache

    private func persist(_ next: Cache) throws {
        try FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(next).write(to: cacheFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheFile.path)
        cache = next
    }

    private static func load(_ file: URL, anchor: String) -> Cache {
        let empty = Cache(account: anchor, revision: 0, digest: nil, base: nil, local: nil, lineages: nil, held: nil)
        guard FileManager.default.fileExists(atPath: file.path) else { return empty }
        do {
            let cache = try JSONDecoder().decode(Cache.self, from: Data(contentsOf: file))
            return cache.account == anchor ? cache : empty
        } catch {
            // Kept beside the new one: it may hold edits that never reached the relay.
            let aside = file.appendingPathExtension("unreadable")
            do {
                if FileManager.default.fileExists(atPath: aside.path) {
                    try FileManager.default.removeItem(at: aside)
                }
                try FileManager.default.moveItem(at: file, to: aside)
            } catch {
                Logger(subsystem: "com.gordonbeeming.myterm", category: "account-layout")
                    .error("Could not set aside an unreadable workspace cache: \(error.localizedDescription)")
            }
            return empty
        }
    }
}
