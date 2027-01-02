import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

struct BrowserTrustOfflineTests {
    @Test func verifiesOnceAndSharesAnIndependentlyEncryptedGroup() async throws {
        let accountID = UUID()
        let anchor = String(repeating: "ab", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let layoutKey = try AccountLayoutKey(generation: 2, key: Data(repeating: 0x27, count: 32))
        let hostSecrets = BrowserTrustMemorySecrets()
        let peerSecrets = BrowserTrustMemorySecrets()
        let host = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: layoutKey, secrets: hostSecrets)
        let peer = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "ipad-a", relay: relay, layoutKey: layoutKey, secrets: peerSecrets)
        let mailbox = BrowserTrustMemoryMailbox(generation: layoutKey.generation)
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var iterator = stream.makeAsyncIterator()
        let offer = Task {
            try await host.offer(mailbox: mailbox) { code in continuation.yield(code) }
        }
        let code = try #require(await iterator.next())
        let joined = try await peer.join(code: code, mailbox: mailbox)
        let trusted = try await offer.value
        #expect(trusted.createdHere)
        #expect(!joined.createdHere)
        let profile = UUID()
        let record = Data("synthetic cookie fixture".utf8)
        let ciphertext = try trusted.seal(record, profile: profile, revision: 9)
        #expect(ciphertext != record)
        #expect(try joined.open(ciphertext, profile: profile, revision: 9) == record)
        #expect(joined.key(profile: profile) == trusted.key(profile: profile))
        #expect(joined.baselineKey(profile: profile) == trusted.baselineKey(profile: profile))
        #expect(try BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                          clientID: "mac-a", secrets: hostSecrets))
        #expect(try BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                          clientID: "ipad-a", secrets: peerSecrets))

        let otherServer = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-b",
            clientID: "ipad-a", relay: relay, layoutKey: layoutKey, secrets: peerSecrets)
        #expect(throws: BrowserTrustError.invalidPayload) {
            try otherServer.current()?.open(ciphertext, profile: profile, revision: 9)
        }

        let rotatedKey = try AccountLayoutKey(generation: 3, key: Data(repeating: 0x42, count: 32))
        let rotatedTrust = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: rotatedKey, secrets: hostSecrets)
        let rotated = try #require(try rotatedTrust.current())
        #expect(rotated.key(profile: profile) == trusted.key(profile: profile))
        #expect(rotated.baselineKey(profile: profile) == trusted.baselineKey(profile: profile))
        let nextCiphertext = try rotated.seal(Data("future synthetic cookie".utf8),
                                              profile: profile, revision: 10)
        #expect(throws: BrowserTrustError.invalidPayload) {
            try trusted.open(nextCiphertext, profile: profile, revision: 10)
        }
        #expect(try rotated.openPrevious(ciphertext, profile: profile, revision: 9,
                                         layoutKey: layoutKey) == record)
    }

    @Test func rejectsMalformedCodeAndForgedPayloadWithoutSavingTrust() async throws {
        let accountID = UUID()
        let anchor = String(repeating: "cd", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let key = try AccountLayoutKey(generation: 1, key: Data(repeating: 0x31, count: 32))
        let secrets = BrowserTrustMemorySecrets()
        let trust = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "ipad-b", relay: relay, layoutKey: key, secrets: secrets)
        let mailbox = BrowserTrustMemoryMailbox(generation: key.generation)
        await #expect(throws: RemoteError.invalidMessage) {
            try await trust.join(code: "not-a-code", mailbox: mailbox)
        }
        #expect(try !BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                           clientID: "ipad-b", secrets: secrets))
        #expect(throws: BrowserTrustError.invalidPayload) {
            try BrowserTrustTestGroup(anchor: anchor, accountID: accountID, serverID: "server-a",
                secret: Data(repeating: 3, count: 32), key: key).open(Data(repeating: 0, count: 48),
                    profile: UUID(), revision: 1)
        }
    }

    @Test func rejectsGrantBeforeChallengeAndDoesNotTrustTheJoiningClient() async throws {
        let accountID = UUID()
        let anchor = String(repeating: "de", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let key = try AccountLayoutKey(generation: 1, key: Data(repeating: 0x18, count: 32))
        let hostSecrets = BrowserTrustMemorySecrets()
        let peerSecrets = BrowserTrustMemorySecrets()
        let host = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: key, secrets: hostSecrets)
        let peer = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "ipad-a", relay: relay, layoutKey: key, secrets: peerSecrets)
        let mailbox = BrowserTrustMemoryMailbox(generation: key.generation, mode: .grantBeforeVerification)
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var iterator = stream.makeAsyncIterator()
        let offer = Task { try await host.offer(mailbox: mailbox) { continuation.yield($0) } }
        let code = try #require(await iterator.next())
        await #expect(throws: BrowserTrustError.invalidPayload) {
            try await peer.join(code: code, mailbox: mailbox)
        }
        offer.cancel()
        await #expect(throws: CancellationError.self) { try await offer.value }
        #expect(try !BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                           clientID: "ipad-a", secrets: peerSecrets))
        #expect(try !BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                           clientID: "mac-a", secrets: hostSecrets))
    }

    @Test func wrongCodeFailsBothSidesAndAReplacementAttemptCanStartImmediately() async throws {
        let accountID = UUID()
        let anchor = String(repeating: "ef", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let key = try AccountLayoutKey(generation: 4, key: Data(repeating: 0x19, count: 32))
        let host = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: key, secrets: BrowserTrustMemorySecrets())
        let peer = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "ipad-a", relay: relay, layoutKey: key, secrets: BrowserTrustMemorySecrets())
        let mailbox = BrowserTrustMemoryMailbox(generation: key.generation)
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var iterator = stream.makeAsyncIterator()
        let offer = Task { try await host.offer(mailbox: mailbox) { continuation.yield($0) } }
        let code = try #require(await iterator.next())
        let replacement = String(code.dropLast()) + (code.last == "0" ? "1" : "0")
        await #expect(throws: RemoteError.wrongPeer) {
            try await peer.join(code: replacement, mailbox: mailbox)
        }
        await #expect(throws: RemoteError.wrongPeer) { try await offer.value }

        let (retryStream, retryContinuation) = AsyncStream<String>.makeStream()
        var retryIterator = retryStream.makeAsyncIterator()
        let retry = Task { try await host.offer(mailbox: mailbox) { retryContinuation.yield($0) } }
        #expect(await retryIterator.next() != nil)
        retry.cancel()
        await #expect(throws: CancellationError.self) { try await retry.value }

        let (finalStream, finalContinuation) = AsyncStream<String>.makeStream()
        var finalIterator = finalStream.makeAsyncIterator()
        let finalRetry = Task { try await host.offer(mailbox: mailbox) { finalContinuation.yield($0) } }
        #expect(await finalIterator.next() != nil)
        finalRetry.cancel()
        await #expect(throws: CancellationError.self) { try await finalRetry.value }
    }

    @Test func retainsBootstrapTrustWhenAcknowledgementWriteIsLostAndHonorsCancellation() async throws {
        let accountID = UUID()
        let anchor = String(repeating: "fa", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let key = try AccountLayoutKey(generation: 5, key: Data(repeating: 0x22, count: 32))
        let hostSecrets = BrowserTrustMemorySecrets()
        let peerSecrets = BrowserTrustMemorySecrets()
        let host = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: key, secrets: hostSecrets)
        let peer = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "ipad-a", relay: relay, layoutKey: key, secrets: peerSecrets)
        let mailbox = BrowserTrustMemoryMailbox(generation: key.generation, mode: .dropAcknowledgement)
        let (stream, continuation) = AsyncStream<String>.makeStream()
        var iterator = stream.makeAsyncIterator()
        let offer = Task { try await host.offer(mailbox: mailbox) { continuation.yield($0) } }
        let code = try #require(await iterator.next())
        await #expect(throws: RemoteError.replayedMessage) {
            try await peer.join(code: code, mailbox: mailbox)
        }
        offer.cancel()
        await #expect(throws: CancellationError.self) { try await offer.value }
        #expect(try BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                          clientID: "mac-a", secrets: hostSecrets))
        #expect(try BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                          clientID: "ipad-a", secrets: peerSecrets))
    }

    @Test func rejectsHighWaterRollbackAfterGenerationAdvance() throws {
        let accountID = UUID()
        let anchor = String(repeating: "bc", count: 32)
        let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
        let secrets = BrowserTrustMemorySecrets()
        let oldKey = try AccountLayoutKey(generation: 2, key: Data(repeating: 0x32, count: 32))
        let newerKey = try AccountLayoutKey(generation: 3, key: Data(repeating: 0x33, count: 32))
        let trust = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: oldKey, secrets: secrets)
        let group = BrowserGroup(anchor: anchor, accountID: accountID, serverID: "server-a",
                                 groupSecret: Data(repeating: 0x44, count: 32), layoutKey: oldKey)
        let secretRecord = try JSONEncoder().encode(BrowserTrustStoredRecord(groupSecret: group.groupSecret,
                                                                              highWater: 2))
        try secrets.write(secretRecord, account: try BrowserTrustStorageKey.make(
            anchor: anchor, accountID: accountID, clientID: "mac-a"))
        let advanced = BrowserTrust(anchor: anchor, accountID: accountID, serverID: "server-a",
            clientID: "mac-a", relay: relay, layoutKey: newerKey, secrets: secrets)
        _ = try #require(try advanced.current())
        #expect(throws: BrowserTrustError.trustChanged) { try trust.current() }
    }
}

private struct BrowserTrustStoredRecord: Codable {
    var createdHere = true
    let groupSecret: Data
    let highWater: UInt32
}

private enum BrowserTrustStorageKey {
    static func make(anchor: String, accountID: UUID, clientID: String) throws -> String {
        let bytes = Data("MyTerm.BrowserTrust.local.v1\0\(anchor)\0\(accountID.uuidString.lowercased())\0\(clientID)".utf8)
        return "browser-trust:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private struct BrowserTrustTestGroup {
    let group: BrowserGroup
    init(anchor: String, accountID: UUID, serverID: String, secret: Data, key: AccountLayoutKey) {
        group = BrowserGroup(anchor: anchor, accountID: accountID, serverID: serverID,
                             groupSecret: secret, layoutKey: key)
    }
    func open(_ data: Data, profile: UUID, revision: UInt64) throws -> Data {
        try group.open(data, profile: profile, revision: revision)
    }
}

private final class BrowserTrustMemorySecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return values[account]
    }
    func write(_ data: Data, account: String) throws {
        lock.lock(); defer { lock.unlock() }
        values[account] = data
    }
    func delete(account: String) throws {
        lock.lock(); defer { lock.unlock() }
        values.removeValue(forKey: account)
    }
}

private actor BrowserTrustMemoryMailbox: BrowserMailbox {
    enum Mode: Sendable, Equatable { case normal, grantBeforeVerification, dropAcknowledgement }
    private let generation: UInt32
    private let mode: Mode
    private var values: [String: (revision: UInt64, data: Data)] = [:]
    init(generation: UInt32, mode: Mode = .normal) {
        self.generation = generation
        self.mode = mode
    }
    func browserRead(key: String, generation requested: UInt32) async throws -> BrowserMailboxValue {
        guard requested == generation else { throw BrowserTrustError.trustChanged }
        guard let current = values[key] else {
            return BrowserMailboxValue(revision: 0, data: Data(), generation: generation)
        }
        return BrowserMailboxValue(revision: current.revision, data: current.data, generation: generation)
    }
    func browserWrite(key: String, expected: UInt64, data: Data, transient: Bool,
                      generation requested: UInt32) async throws -> Bool {
        guard requested == generation else { throw BrowserTrustError.trustChanged }
        let revision = values[key]?.revision ?? 0
        guard revision == expected else { return false }
        if mode == .dropAcknowledgement,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["state"] as? String == "acknowledged" {
            return false
        }
        var storedData = data
        if mode == .grantBeforeVerification,
           var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           object["state"] as? String == "join" {
            object["state"] = "grant"
            object["initiatorProof"] = Data(repeating: 7, count: 32).base64URL
            object["grant"] = Data(repeating: 8, count: 60).base64URL
            storedData = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        }
        values[key] = (revision + 1, storedData)
        return true
    }
}
