import CryptoKit
import Foundation
import os
import Testing
@testable import MyTermRemote

private let anchor = String(repeating: "a", count: 64)
private let layoutKey = try! AccountLayoutKey(generation: 1, key: Data(repeating: 7, count: 32))

private final class FakeStateStorage: AccountStateStorage, Sendable {
    struct State {
        var revision: Int64 = 0
        var ciphertext: Data?
        var offline = false
        var writes = 0
        /// Run before the next write, as another device's write landing first would.
        var beforeWrite: (@Sendable (inout State) -> Void)?
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func read() async throws -> (revision: Int64, ciphertext: Data)? {
        try state.withLock { state in
            if state.offline { throw RemoteError.offline }
            return state.ciphertext.map { (state.revision, $0) }
        }
    }

    func write(expectedRevision: Int64, ciphertext: Data) async throws -> Int64 {
        try state.withLock { state in
            if state.offline { throw RemoteError.offline }
            let interrupt = state.beforeWrite
            state.beforeWrite = nil
            interrupt?(&state)
            guard state.revision == expectedRevision else { throw RemoteError.server(status: 409) }
            state.revision += 1
            state.ciphertext = ciphertext
            state.writes += 1
            return state.revision
        }
    }

    func put(_ layout: AccountLayout, key: AccountLayoutKey = layoutKey) throws {
        var layout = layout
        if state.withLock({ $0.ciphertext }) != nil, layout.lineage == nil {
            layout.lineage = try stored(key: key).lineage
        }
        let next = state.withLock { $0.revision } + 1
        let sealed = try AccountLayoutSeal.seal(layout, key: key, anchor: anchor, revision: next)
        state.withLock {
            $0.revision += 1
            $0.ciphertext = sealed
        }
    }

    func stored(key: AccountLayoutKey = layoutKey) throws -> AccountLayout {
        let data = try #require(state.withLock { $0.ciphertext })
        return try AccountLayoutSeal.open(data, key: key, anchor: anchor)
    }
}

/// Holds every cache these tests write. Swift Testing has no teardown a default argument could use, so
/// the folder goes when the test process ends.
private let cacheFolder: URL = {
    atexit { try? FileManager.default.removeItem(at: cacheFolder) }
    return FileManager.default.temporaryDirectory.appendingPathComponent("myterm-layout-\(UUID().uuidString)")
}()

private func temporaryCache() -> URL {
    cacheFolder.appendingPathComponent("\(UUID().uuidString)/cache.json")
}

private func makeStore(_ storage: FakeStateStorage, cache: URL = temporaryCache(),
                       key: AccountLayoutKey? = layoutKey) -> AccountLayoutStore {
    AccountLayoutStore(anchor: anchor, storage: storage, key: { key }, cache: cache)
}

private let start = layout(workspace("w1", [("g1", ["a"])]))

@Test func storeTreatsMissingStateAsEmptyAndWritesOnTheFirstEdit() async throws {
    let storage = FakeStateStorage()
    let store = makeStore(storage)
    try await store.refresh()
    #expect(await store.status == .empty)
    #expect(await store.current == AccountLayout())
    #expect(storage.state.withLock { $0.writes } == 0)
    try await store.edit { $0 = start }
    try await store.refresh()
    #expect(try storage.stored() == start)
    #expect(await store.status == .synced)
    #expect(await store.revision == 1)
}

@Test func storeRetriesAClashByMerging() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage)
    try await store.refresh()
    var theirs = start
    theirs.editTabs(0, 0) { $0.append(tab("theirs")) }
    let sealed = try AccountLayoutSeal.seal(theirs, key: layoutKey, anchor: anchor, revision: 2)
    storage.state.withLock {
        $0.beforeWrite = {
            $0.revision += 1
            $0.ciphertext = sealed
        }
    }
    try await store.edit { $0.editTabs(0, 0) { $0.append(tab("mine")) } }
    try await store.refresh()
    #expect(try storage.stored().shape == "w1:g1[a,theirs,mine]")
    #expect(await store.current?.shape == "w1:g1[a,theirs,mine]")
}

@Test func storeKeepsOfflineEditsAcrossARestartAndMergesThemLater() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let cache = temporaryCache()
    let first = makeStore(storage, cache: cache)
    try await first.refresh()
    storage.state.withLock { $0.offline = true }
    try await first.edit { $0.editTabs(0, 0) { $0.append(tab("offline")) } }
    await #expect(throws: RemoteError.offline) { try await first.refresh() }
    #expect(await first.status == .offline(pendingEdits: true))
    await first.close()

    let second = makeStore(storage, cache: cache)
    #expect(await second.current?.shape == "w1:g1[a,offline]")
    var theirs = start
    theirs.workspaces[0].title = "Renamed elsewhere"
    try storage.put(theirs)
    storage.state.withLock { $0.offline = false }
    try await second.refresh()
    let stored = try storage.stored()
    #expect(stored.shape == "w1:g1[a,offline]")
    #expect(stored.workspaces[0].title == "Renamed elsewhere")
}

@Test func storeNeverOverwritesACopyItCannotOpen() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let cache = temporaryCache()
    let store = makeStore(storage, cache: cache)
    try await store.refresh()
    var bytes = try #require(storage.state.withLock { $0.ciphertext })
    bytes[bytes.count - 1] ^= 1
    let damaged = bytes
    storage.state.withLock {
        $0.revision += 1
        $0.ciphertext = damaged
    }
    await #expect(throws: AccountError.layoutUndecryptable) { try await store.refresh() }
    await #expect(throws: AccountError.layoutUndecryptable) { try await store.edit { $0.workspaces = [] } }
    #expect(storage.state.withLock { $0.ciphertext } == damaged)
    #expect(await store.current == start)
}

@Test func storeShowsButNeverWritesANewerVersion() async throws {
    let storage = FakeStateStorage()
    var newer = start
    newer.version = 2
    let json = try AccountLayoutSeal.encode(newer)
    try storage.put(start)
    let sealed = try sealRaw(json, revision: 2)
    storage.state.withLock {
        $0.revision += 1
        $0.ciphertext = sealed
    }
    let store = makeStore(storage)
    await #expect(throws: AccountError.layoutReadOnly) { try await store.refresh() }
    #expect(await store.current?.shape == "w1:g1[a]")
    await #expect(throws: AccountError.layoutReadOnly) { try await store.edit { $0.workspaces = [] } }
    #expect(storage.state.withLock { $0.writes } == 0)
}

@Test func unsentEditsOutliveACopyFromANewerVersion() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let cache = temporaryCache()
    let first = makeStore(storage, cache: cache)
    try await first.refresh()
    storage.state.withLock { $0.offline = true }
    try await first.edit { $0.editTabs(0, 0) { $0.append(tab("unsent")) } }
    await #expect(throws: RemoteError.offline) { try await first.refresh() }

    var newer = try storage.stored()
    newer.version = 2
    newer.workspaces[0].title = "From a newer MyTerm"
    let sealed = try sealRaw(try AccountLayoutSeal.encode(newer), revision: 2)
    storage.state.withLock {
        $0.revision += 1
        $0.ciphertext = sealed
        $0.offline = false
    }
    await #expect(throws: AccountError.layoutReadOnly) { try await first.refresh() }
    #expect(await first.current?.shape == "w1:g1[a]")
    #expect(storage.state.withLock { $0.writes } == 0)
    await first.close()

    // The layout is one this version can write again, here because the account went back to it.
    var writable = newer
    writable.version = 1
    try storage.put(writable)
    let second = makeStore(storage, cache: cache)
    try await second.refresh()
    #expect(try storage.stored().shape == "w1:g1[a,unsent]")
    #expect(try storage.stored().workspaces[0].title == "From a newer MyTerm")
    #expect(await second.status == .synced)
}

@Test func storeLeavesTheStoredCopyWhenAnEditIsTooLarge() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage)
    try await store.refresh()
    await #expect(throws: AccountError.self) {
        try await store.edit { layout in
            layout.snippets = (0..<3_000).map { .init(id: UUID().uuidString, title: "\($0)", text: UUID().uuidString) }
        }
    }
    #expect(await store.current == start)
    #expect(try storage.stored() == start)
}

@Test func storeResealsAfterTheKeyRotates() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let next = try AccountLayoutKey(generation: 2, key: Data(repeating: 9, count: 32))
    let held = OSAllocatedUnfairLock(initialState: layoutKey)
    let store = AccountLayoutStore(anchor: anchor, storage: storage, key: { held.withLock { $0 } },
                                   cache: temporaryCache())
    try await store.refresh()
    held.withLock { $0 = next }
    try await store.refresh()
    #expect(try storage.stored(key: next) == start)
}

@Test func storeAsksForTheKeyItLacks() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage, key: nil)
    await #expect(throws: AccountError.layoutKeyNeeded(generation: 1)) { try await store.refresh() }
    #expect(await store.status == .needsKey(generation: 1))
    await #expect(throws: AccountError.layoutNotLoaded) { try await store.edit { $0.workspaces = [] } }
}

/// Seals bytes the public `seal` would refuse, as a newer MyTerm would write them.
private func sealRaw(_ json: Data, revision: UInt8) throws -> Data {
    let header = Data([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, revision])
    let compressed = try AccountLayoutSeal.zlib(json)
    let box = try AES.GCM.seal(compressed, using: SymmetricKey(data: layoutKey.key),
                               authenticating: Data(("myterm-layout-v1" + anchor).utf8) + header)
    return header + (try #require(box.combined))
}

@Test func sealRoundTripsAndKeepsUnknownFields() throws {
    let json = #"{"version":1,"later":{"a":[1,true,null]},"servers":[],"folders":[],"snippets":[],"workspaces":[{"id":"w","title":"t","isPinned":false,"order":0,"new":"x","layout":{"group":"g"},"groups":[{"id":"g","tabs":[{"id":"a","title":"a","kind":"hologram","serverID":"s","shine":2.5}]}]}]}"#
    let decoded = try JSONDecoder().decode(AccountLayout.self, from: Data(json.utf8))
    let sealed = try AccountLayoutSeal.seal(decoded, key: layoutKey, anchor: anchor, revision: 6)
    #expect(sealed.prefix(13) == Data([1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 6]))
    #expect(try AccountLayoutSeal.header(of: sealed) == .init(generation: 1, revision: 6))
    let opened = try AccountLayoutSeal.open(sealed, key: layoutKey, anchor: anchor)
    #expect(opened == decoded)
    let written = String(decoding: try AccountLayoutSeal.encode(opened), as: UTF8.self)
    for field in [#""later":{"a":[1,true,null]}"#, #""new":"x""#, #""shine":2.5"#, #""kind":"hologram""#] {
        #expect(written.contains(field))
    }
}

@Test func sealRejectsTamperingAnywhere() throws {
    let sealed = try AccountLayoutSeal.seal(start, key: layoutKey, anchor: anchor, revision: 6)
    for index in [12, 13, 25, sealed.count / 2, sealed.count - 1] {
        var damaged = sealed
        damaged[index] ^= 1
        #expect(throws: AccountError.layoutUndecryptable) {
            try AccountLayoutSeal.open(damaged, key: layoutKey, anchor: anchor)
        }
    }
    #expect(throws: AccountError.layoutUndecryptable) {
        try AccountLayoutSeal.open(sealed, key: layoutKey, anchor: String(repeating: "b", count: 64))
    }
    var otherGeneration = sealed
    otherGeneration[4] = 2
    #expect(throws: AccountError.layoutKeyNeeded(generation: 2)) {
        try AccountLayoutSeal.open(otherGeneration, key: layoutKey, anchor: anchor)
    }
    var newerFormat = sealed
    newerFormat[0] = 2
    #expect(throws: AccountError.layoutReadOnly) {
        try AccountLayoutSeal.open(newerFormat, key: layoutKey, anchor: anchor)
    }
}

/// Adds one workspace and saves it.
private func add(_ id: String, to store: AccountLayoutStore) async throws {
    try await store.edit { $0.workspaces.append(workspace(id, [("g\(id)", ["t\(id)"])])) }
    try await store.refresh()
}

private func ids(_ layout: AccountLayout?) -> Set<String> { Set(layout?.workspaces.map(\.id) ?? []) }

@Test func aRelayRolledBackNeverDeletesWhatWasAddedSince() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage)
    try await store.refresh()
    let old = storage.state.withLock { ($0.revision, $0.ciphertext) }
    for id in ["w2", "w3", "w4"] { try await add(id, to: store) }
    storage.state.withLock {
        $0.revision = old.0
        $0.ciphertext = old.1
    }
    try await store.refresh()
    #expect(ids(await store.current) == ["w1", "w2", "w3", "w4"])
    #expect(ids(try storage.stored()) == ["w1", "w2", "w3", "w4"])
    #expect(await store.revision == old.0 + 1)
}

@Test func anOldCopyReplayedUnderAHigherRevisionDeletesNothing() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage)
    try await store.refresh()
    let old = storage.state.withLock { $0.ciphertext }
    try await add("w2", to: store)
    storage.state.withLock {
        $0.revision = 40
        $0.ciphertext = old
    }
    try await store.refresh()
    #expect(ids(await store.current) == ["w1", "w2"])
    #expect(ids(try storage.stored()) == ["w1", "w2"])
    let sealed = try #require(storage.state.withLock { $0.ciphertext })
    #expect(try AccountLayoutSeal.header(of: sealed).revision == 41)
}

@Test func twoDevicesRecoveringFromOneRollbackAgree() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let first = makeStore(storage)
    let second = makeStore(storage)
    try await first.refresh()
    let old = storage.state.withLock { ($0.revision, $0.ciphertext) }
    try await add("w2", to: first)
    try await second.refresh()
    try await add("w3", to: second)
    try await first.refresh()
    storage.state.withLock {
        $0.revision = old.0
        $0.ciphertext = old.1
    }
    // Each holds an edit the relay never got.
    storage.state.withLock { $0.offline = true }
    try await first.edit { $0.workspaces.append(workspace("a", [("ga", ["ta"])])) }
    try await second.edit { $0.workspaces.append(workspace("b", [("gb", ["tb"])])) }
    storage.state.withLock { $0.offline = false }
    try await first.refresh()
    try await second.refresh()
    try await first.refresh()
    #expect(ids(await first.current) == ["w1", "w2", "w3", "a", "b"])
    #expect(await first.current == second.current)
    #expect(try await storage.stored() == first.current)
}

@Test func vanishedStateIsWrittenAgainWithUnsentEdits() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let store = makeStore(storage)
    try await store.refresh()
    try await add("w2", to: store)
    storage.state.withLock { $0.offline = true }
    try await store.edit { $0.workspaces.append(workspace("w3", [("g3", ["t3"])])) }
    storage.state.withLock {
        $0.revision = 0
        $0.ciphertext = nil
        $0.offline = false
    }
    try await store.refresh()
    #expect(ids(await store.current) == ["w1", "w2", "w3"])
    #expect(ids(try storage.stored()) == ["w1", "w2", "w3"])
}

@Test func aDeviceHoldingOnlyTheNewKeyFetchesTheOldOneAndReseals() async throws {
    let storage = FakeStateStorage()
    try storage.put(start)
    let next = try AccountLayoutKey(generation: 2, key: Data(repeating: 9, count: 32))
    let store = AccountLayoutStore(anchor: anchor, storage: storage, key: { next }, cache: temporaryCache(),
                                   keyForGeneration: { $0 == 1 ? layoutKey : nil })
    try await store.refresh()
    #expect(await store.current == start)
    #expect(await store.status == .synced)
    #expect(try storage.stored(key: next) == start)
}

@Test func aDeviceOfflineThroughARollbackKeepsWhatOnlyItSaw() async throws {
    let storage = FakeStateStorage()
    let writer = makeStore(storage)
    let away = makeStore(storage)
    try await writer.refresh()
    try await add("w1", to: writer)
    let old = storage.state.withLock { ($0.revision, $0.ciphertext) }
    try await add("w2", to: writer)
    let before = try storage.stored().lineage
    // Only the device about to go away ever holds w3 besides the relay.
    try await away.refresh()
    try await add("w3", to: away)
    let seen = await away.revision
    try await writer.refresh()
    try await writer.edit { $0.workspaces.removeAll { $0.id == "w3" } }
    storage.state.withLock {
        $0.revision = old.0
        $0.ciphertext = old.1
    }
    var count = 0
    repeat {
        count += 1
        try await add("n\(count)", to: writer)
    } while await writer.revision <= seen
    #expect(try storage.stored().lineage != before)

    try await away.refresh()
    #expect(ids(await away.current).isSuperset(of: ["w1", "w2", "w3", "n1"]))
    let writers = await writer.current?.lineage
    #expect(try storage.stored().lineage == writers)
}

@Test func devicesNoticingARollbackTogetherSettleOnOneLineage() async throws {
    let storage = FakeStateStorage()
    let first = makeStore(storage)
    let second = makeStore(storage)
    try await first.refresh()
    try await add("w1", to: first)
    let old = storage.state.withLock { ($0.revision, $0.ciphertext) }
    try await add("w2", to: first)
    try await second.refresh()
    storage.state.withLock {
        $0.revision = old.0
        $0.ciphertext = old.1
    }
    async let a: Void = first.refresh()
    async let b: Void = second.refresh()
    _ = try await (a, b)
    try await first.refresh()
    try await second.refresh()
    let lineage = try storage.stored().lineage
    let firsts = await first.current?.lineage
    let seconds = await second.current?.lineage
    #expect(firsts == lineage)
    #expect(seconds == lineage)
    #expect(ids(await first.current) == ["w1", "w2"])
    let writes = storage.state.withLock { $0.writes }
    try await first.refresh()
    try await second.refresh()
    #expect(storage.state.withLock { $0.writes } == writes)
}
