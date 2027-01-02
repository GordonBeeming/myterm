import CryptoKit
import Foundation

/// A verified browser sharing group. The account layout key is deliberately only a rotation
/// input: it cannot decrypt browser data without the independently stored group secret.
public struct BrowserGroup: Sendable {
    private let anchor: String
    private let accountID: UUID
    private let serverID: String
    let groupSecret: Data
    fileprivate let layoutKey: AccountLayoutKey
    public let createdHere: Bool

    init(anchor: String, accountID: UUID, serverID: String,
         groupSecret: Data, layoutKey: AccountLayoutKey, createdHere: Bool = false) {
        self.anchor = anchor
        self.accountID = accountID
        self.serverID = serverID
        self.groupSecret = groupSecret
        self.createdHere = createdHere
        self.layoutKey = layoutKey
    }

    public func key(profile: UUID) -> String {
        let digest = HMAC<SHA256>.authenticationCode(
            for: Self.context("mailbox", anchor: anchor, accountID: accountID,
                              serverID: serverID, profile: profile),
            using: SymmetricKey(data: groupSecret))
        return Data(digest).map { String(format: "%02x", $0) }.joined()
    }

    public func baselineKey(profile: UUID) -> String {
        let digest = HMAC<SHA256>.authenticationCode(
            for: Self.context("baseline", anchor: anchor, accountID: accountID,
                              serverID: serverID, profile: profile),
            using: SymmetricKey(data: groupSecret))
        return "browser-baseline:" + Data(digest).base64URL
    }

    public func seal(_ data: Data, profile: UUID, revision: UInt64) throws -> Data {
        guard data.count <= 512 * 1024 else { throw BrowserTrustError.payloadTooLarge }
        let header = Self.header(generation: layoutKey.generation, revision: revision)
        let box = try AES.GCM.seal(data, using: SymmetricKey(data: workingKey()),
            authenticating: Self.context("payload", anchor: anchor, accountID: accountID,
                serverID: serverID, profile: profile) + header)
        guard let combined = box.combined else { throw BrowserTrustError.invalidPayload }
        return header + combined
    }

    public func open(_ data: Data, profile: UUID, revision: UInt64) throws -> Data {
        try open(data, profile: profile, revision: revision, expected: layoutKey)
    }

    public func openPrevious(_ data: Data, profile: UUID, revision: UInt64,
                             layoutKey: AccountLayoutKey) throws -> Data {
        try open(data, profile: profile, revision: revision, expected: layoutKey)
    }

    private func open(_ data: Data, profile: UUID, revision: UInt64,
                      expected: AccountLayoutKey) throws -> Data {
        guard data.count >= 13 + 28, data.first == 1 else { throw BrowserTrustError.invalidPayload }
        let generation = data[1..<5].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let encodedRevision = data[5..<13].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard generation == expected.generation, encodedRevision == revision else {
            throw BrowserTrustError.invalidPayload
        }
        let header = Data(data.prefix(13))
        do {
            let box = try AES.GCM.SealedBox(combined: Data(data.dropFirst(13)))
            let clear = try AES.GCM.open(box, using: SymmetricKey(data: workingKey(for: expected)),
                authenticating: Self.context("payload", anchor: anchor, accountID: accountID,
                    serverID: serverID, profile: profile) + header)
            guard clear.count <= 512 * 1024 else { throw BrowserTrustError.payloadTooLarge }
            return clear
        } catch let error as BrowserTrustError { throw error }
        catch { throw BrowserTrustError.invalidPayload }
    }

    private func workingKey(for key: AccountLayoutKey? = nil) -> Data {
        let selected = key ?? layoutKey
        let info = Self.context("working-key", anchor: anchor, accountID: accountID,
                                serverID: serverID) + Self.u32(selected.generation)
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: groupSecret),
            salt: selected.key, info: info, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    private static func header(generation: UInt32, revision: UInt64) -> Data {
        Data([1]) + u32(generation) + u64(revision)
    }
    fileprivate static func u32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
    fileprivate static func u64(_ value: UInt64) -> Data {
        Data((0..<8).map { UInt8(truncatingIfNeeded: value >> (56 - $0 * 8)) })
    }
    fileprivate static func context(_ purpose: String, anchor: String, accountID: UUID,
                                    serverID: String, profile: UUID? = nil) -> Data {
        var result = Data("MyTerm.BrowserTrust.v1\0\(purpose)\0\(anchor)\0\(accountID.uuidString.lowercased())\0\(serverID)".utf8)
        if let profile { result += Data("\0\(profile.uuidString.lowercased())".utf8) }
        return result
    }
}

public enum BrowserTrustError: Error, LocalizedError, Sendable, Equatable {
    case alreadyTrusted, noTrust, invalidPayload, payloadTooLarge, trustChanged, rendezvousBusy
    public var errorDescription: String? {
        switch self {
        case .alreadyTrusted: "This client is already verified. Reset browser sharing before joining another group."
        case .noTrust: "This client has no verified browser sharing group."
        case .invalidPayload: "The browser sharing record could not be authenticated."
        case .payloadTooLarge: "The browser sharing record exceeds the supported size."
        case .trustChanged: "Browser sharing trust changed during verification."
        case .rendezvousBusy: "Another browser verification is already in progress for this server."
        }
    }
}

/// Account-scoped, client-local trust. Trust is stored independently of the account layout key.
public struct BrowserTrust: Sendable {
    private static let epochs = BrowserTrustEpochs()
    private let anchor: String
    private let accountID: UUID
    private let serverID: String
    private let clientID: String
    private let relay: RelayEndpoint
    private let layoutKey: AccountLayoutKey
    private let secrets: any SecretStore
    private let storageAccount: String

    public init(anchor: String, accountID: UUID, serverID: String, clientID: String,
                relay: RelayEndpoint, layoutKey: AccountLayoutKey, secrets: any SecretStore) {
        self.anchor = anchor
        self.accountID = accountID
        self.serverID = serverID
        self.clientID = clientID
        self.relay = relay
        self.layoutKey = layoutKey
        self.secrets = secrets
        storageAccount = Self.storageKey(anchor: anchor, accountID: accountID, clientID: clientID)
    }

    public static func hasTrust(anchor: String, accountID: UUID, clientID: String,
                                secrets: any SecretStore) throws -> Bool {
        let key = storageKey(anchor: anchor, accountID: accountID, clientID: clientID)
        return try epochs.withLock { _ in try secrets.read(account: key) != nil }
    }

    public static func forget(anchor: String, accountID: UUID, clientID: String,
                              secrets: any SecretStore) throws {
        let key = storageKey(anchor: anchor, accountID: accountID, clientID: clientID)
        try epochs.forget(key) { try secrets.delete(account: key) }
    }

    public func current() throws -> BrowserGroup? {
        let (epoch, stored) = try Self.epochs.read(storageAccount) { try secrets.read(account: storageAccount) }
        guard let stored else { return nil }
        let record = try JSONDecoder().decode(TrustRecord.self, from: stored)
        guard record.highWater <= layoutKey.generation else { throw BrowserTrustError.trustChanged }
        if record.highWater < layoutKey.generation {
            try Self.store(record.groupSecret, anchor: anchor, accountID: accountID, clientID: clientID,
                           generation: layoutKey.generation, secrets: secrets,
                           expectedEpoch: epoch)
        }
        return BrowserGroup(anchor: anchor, accountID: accountID, serverID: serverID,
                            groupSecret: record.groupSecret, layoutKey: layoutKey, createdHere: record.createdHere)
    }

    public func reset() throws {
        try Self.forget(anchor: anchor, accountID: accountID, clientID: clientID, secrets: secrets)
    }

    public func offer(mailbox: any BrowserMailbox,
                      beforeGrant: @escaping @Sendable () async throws -> Void = {},
                      show: @escaping @Sendable (String) async -> Void) async throws -> BrowserGroup {
        let trustEpoch = Self.epochs.value(storageAccount)
        let existing = try current()
        let initial = existing ?? BrowserGroup(anchor: anchor, accountID: accountID, serverID: serverID,
            groupSecret: Self.randomBytes(32), layoutKey: layoutKey, createdHere: true)
        let nonce = Self.randomBytes(32)
        let key = Self.rendezvousKey(anchor: anchor, accountID: accountID,
                                     serverID: serverID, generation: layoutKey.generation)
        let code = try Self.freshCode()
        let agreement = P256.KeyAgreement.PrivateKey()
        let signing = Curve25519.Signing.PrivateKey()
        let record = Rendezvous(state: .offer, anchor: anchor, accountID: accountID.uuidString.lowercased(),
            serverID: serverID, generation: layoutKey.generation, nonce: nonce.base64URL,
            initiatorSigning: signing.publicKey.rawRepresentation.base64URL,
            initiatorAgreement: agreement.publicKey.x963Representation.base64URL,
            pakeMessage: "", peerSigning: nil, peerAgreement: nil,
            peerMessage: nil, initiatorProof: nil, grant: nil, acknowledgement: nil)
        try await Self.writeNew(record, key: key, mailbox: mailbox, generation: layoutKey.generation)
        do {
            await show(code.digits)
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + .seconds(300)
            while ContinuousClock.now < deadline {
                try Self.requireUnchanged(self, initial: initial, expectedExisting: existing != nil)
                let value = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
                guard value.generation == layoutKey.generation else { throw BrowserTrustError.trustChanged }
                if let failed = try? Self.decodeRendezvous(value.data),
                   failed.nonce == nonce.base64URL, failed.state == .failed { throw RemoteError.wrongPeer }
                if var peer = try? Self.decodeRendezvous(value.data), peer.state == .join,
                   Self.matches(peer, anchor: anchor, accountID: accountID, serverID: serverID,
                                generation: layoutKey.generation), peer.nonce == nonce.base64URL {
                    guard let peerSigningBytes = Data(base64URL: peer.peerSigning ?? ""),
                          let peerAgreementBytes = Data(base64URL: peer.peerAgreement ?? ""),
                          let peerMessage = Data(base64URL: peer.peerMessage ?? "") else {
                        throw BrowserTrustError.invalidPayload
                    }
                    let peerSigning = try Curve25519.Signing.PublicKey(rawRepresentation: peerSigningBytes)
                    let peerAgreement = try P256.KeyAgreement.PublicKey(x963Representation: peerAgreementBytes)
                    let joinedBinding = try Self.binding(anchor: anchor, relay: relay, accountID: accountID,
                        serverID: serverID, generation: layoutKey.generation, nonce: nonce,
                        applicant: signing.publicKey, approver: peerSigning,
                        applicantAgreement: agreement.publicKey, approverAgreement: peerAgreement)
                    let joinedPAKE = try EndpointApprovalPAKE(role: .applicant, code: code, binding: joinedBinding)
                    let ownMessage = joinedPAKE.message
                    let proof = try joinedPAKE.confirmation(for: peerMessage)
                    peer.state = .challenge
                    peer.pakeMessage = ownMessage.base64URL
                    peer.initiatorProof = proof.base64URL
                    try await Self.casWrite(peer, key: key, revision: value.revision,
                                            mailbox: mailbox, generation: layoutKey.generation)
                    let challengeDeadline = deadline
                    var verifiedPeer = false
                    while ContinuousClock.now < challengeDeadline {
                        try Self.requireUnchanged(self, initial: initial, expectedExisting: existing != nil)
                        let response = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
                        guard response.generation == layoutKey.generation else { throw BrowserTrustError.trustChanged }
                        if let answered = try? Self.decodeRendezvous(response.data),
                           answered.state == .proof, answered.generation == layoutKey.generation,
                           let encodedProof = Data(base64URL: answered.peerMessage ?? "") {
                            _ = try joinedPAKE.verifyPeer(encodedProof)
                            verifiedPeer = true
                            break
                        }
                        if let failed = try? Self.decodeRendezvous(response.data), failed.state == .failed {
                            throw RemoteError.wrongPeer
                        }
                        try await Self.pause()
                    }
                    guard verifiedPeer else { throw RemoteError.expiredPairing }
                    try Self.requireUnchanged(self, initial: initial, expectedExisting: existing != nil)
                    try Task.checkCancellation()
                    if existing == nil {
                        try Self.store(initial.groupSecret, createdHere: true, anchor: anchor, accountID: accountID,
                                       clientID: clientID, generation: layoutKey.generation, secrets: secrets,
                                       expectedEpoch: trustEpoch)
                    }
                    // Publish the existing client's open profiles first. Otherwise a
                    // joining client's anonymous jar can win the first conditional write.
                    try await beforeGrant()
                    try Task.checkCancellation()
                    try Self.requireUnchanged(self, initial: initial, expectedExisting: true)
                    guard ContinuousClock.now < deadline else { throw RemoteError.expiredPairing }
                    let wrapKey = Self.wrapKey(try agreement.sharedSecretFromKeyAgreement(with: peerAgreement),
                                               binding: joinedBinding)
                    let wrapped = try AES.GCM.seal(initial.groupSecret, using: wrapKey,
                                                   authenticating: joinedBinding.canonicalBytes())
                    let response = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
                    guard response.generation == layoutKey.generation else { throw BrowserTrustError.trustChanged }
                    peer = try Self.decodeRendezvous(response.data)
                    guard peer.state == .proof, peer.generation == layoutKey.generation else {
                        throw BrowserTrustError.invalidPayload
                    }
                    peer.state = .grant
                    peer.grant = wrapped.combined?.base64URL
                    guard peer.grant != nil else { throw BrowserTrustError.invalidPayload }
                    try Task.checkCancellation()
                    try await Self.casWrite(peer, key: key, revision: response.revision,
                                            mailbox: mailbox, generation: layoutKey.generation)
                    while ContinuousClock.now < deadline {
                        try Self.requireUnchanged(self, initial: initial, expectedExisting: true)
                        let next = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
                        guard next.generation == layoutKey.generation else { throw BrowserTrustError.trustChanged }
                        if let failed = try? Self.decodeRendezvous(next.data),
                           failed.nonce == nonce.base64URL, failed.state == .failed { throw RemoteError.wrongPeer }
                        if let ack = try? Self.decodeRendezvous(next.data), ack.state == .acknowledged,
                           let received = Data(base64URL: ack.acknowledgement ?? "") {
                            let expected = Data(HMAC<SHA256>.authenticationCode(
                                for: Data("ack".utf8) + nonce, using: SymmetricKey(data: initial.groupSecret)))
                            guard received == expected else { throw BrowserTrustError.invalidPayload }
                            return initial
                        }
                        try await Self.pause()
                    }
                    throw RemoteError.expiredPairing
                }
                try await Self.pause()
            }
            throw RemoteError.expiredPairing
        } catch {
            await Self.cleanupAttempt(mailbox: mailbox, key: key, nonce: nonce.base64URL,
                anchor: anchor, accountID: accountID, serverID: serverID,
                generation: layoutKey.generation)
            throw error
        }
    }

    public func join(code: String, mailbox: any BrowserMailbox) async throws -> BrowserGroup {
        let trustEpoch = Self.epochs.value(storageAccount)
        guard try current() == nil else { throw BrowserTrustError.alreadyTrusted }
        guard let parsedCode = EndpointApprovalCode(code) else { throw RemoteError.invalidMessage }
        let key = Self.rendezvousKey(anchor: anchor, accountID: accountID,
                                     serverID: serverID, generation: layoutKey.generation)
        let offered = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
        guard offered.generation == layoutKey.generation,
              let record = try? Self.decodeRendezvous(offered.data), record.state == .offer,
              record.anchor == anchor, record.accountID == accountID.uuidString.lowercased(),
              record.serverID == serverID, record.generation == layoutKey.generation,
              let nonce = Data(base64URL: record.nonce), nonce.count == 32,
              let initiatorSigningBytes = Data(base64URL: record.initiatorSigning),
              let initiatorAgreementBytes = Data(base64URL: record.initiatorAgreement) else {
            throw RemoteError.unknownPairing
        }
        let initiatorSigning = try Curve25519.Signing.PublicKey(rawRepresentation: initiatorSigningBytes)
        let initiatorAgreement = try P256.KeyAgreement.PublicKey(x963Representation: initiatorAgreementBytes)
        let signing = Curve25519.Signing.PrivateKey()
        let agreement = P256.KeyAgreement.PrivateKey()
        let binding = try Self.binding(anchor: anchor, relay: relay, accountID: accountID,
            serverID: serverID, generation: layoutKey.generation, nonce: nonce,
            applicant: initiatorSigning, approver: signing.publicKey,
            applicantAgreement: initiatorAgreement, approverAgreement: agreement.publicKey)
        let pake = try EndpointApprovalPAKE(role: .approver, code: parsedCode, binding: binding)
        var joined = record
        joined.state = .join
        joined.peerSigning = signing.publicKey.rawRepresentation.base64URL
        joined.peerAgreement = agreement.publicKey.x963Representation.base64URL
        joined.peerMessage = pake.message.base64URL
        try await Self.casWrite(joined, key: key, revision: offered.revision,
                                mailbox: mailbox, generation: layoutKey.generation)
        do {
            let deadline = ContinuousClock.now + .seconds(300)
            var didVerifyChallenge = false
            while ContinuousClock.now < deadline {
                try Self.requireNoTrust(self)
                let value = try await mailbox.browserRead(key: key, generation: layoutKey.generation)
                guard value.generation == layoutKey.generation,
                      let grant = try? Self.decodeRendezvous(value.data), grant.nonce == nonce.base64URL else {
                    throw RemoteError.unknownPairing
                }
                guard Self.matches(grant, anchor: anchor, accountID: accountID, serverID: serverID,
                                   generation: layoutKey.generation) else { throw RemoteError.unknownPairing }
                if grant.state == .grant, !didVerifyChallenge {
                    throw BrowserTrustError.invalidPayload
                }
                if grant.state == .failed {
                    throw RemoteError.wrongPeer
                }
                if grant.state == .challenge,
                   let initiatorMessage = Data(base64URL: grant.pakeMessage) {
                    let response = try pake.confirmation(for: initiatorMessage)
                    guard let initiatorProof = Data(base64URL: grant.initiatorProof ?? "") else {
                        throw BrowserTrustError.invalidPayload
                    }
                    do {
                        _ = try pake.verifyPeer(initiatorProof)
                    } catch {
                        var failed = grant
                        failed.state = .failed
                        failed.peerMessage = nil
                        try await Self.casWrite(failed, key: key, revision: value.revision,
                                                mailbox: mailbox, generation: layoutKey.generation)
                        throw error
                    }
                    didVerifyChallenge = true
                    var proofRecord = grant
                    proofRecord.state = .proof
                    proofRecord.peerMessage = response.base64URL
                    try await Self.casWrite(proofRecord, key: key, revision: value.revision,
                                            mailbox: mailbox, generation: layoutKey.generation)
                    try await Self.pause()
                    continue
                }
                if grant.state == .grant, didVerifyChallenge,
                   let wrapped = Data(base64URL: grant.grant ?? ""),
                   let proof = Data(base64URL: grant.initiatorProof ?? "") {
                    // The PAKE proof was checked in the challenge phase; this field is retained as
                    // transcript evidence, while the encrypted grant authenticates the ECDH result.
                    guard !proof.isEmpty else { throw BrowserTrustError.invalidPayload }
                    let groupSecret = try AES.GCM.open(AES.GCM.SealedBox(combined: wrapped),
                        using: Self.wrapKey(try agreement.sharedSecretFromKeyAgreement(with: initiatorAgreement),
                                           binding: binding),
                        authenticating: binding.canonicalBytes())
                    guard groupSecret.count == 32 else { throw BrowserTrustError.invalidPayload }
                    try Task.checkCancellation()
                    try Self.store(groupSecret, anchor: anchor, accountID: accountID, clientID: clientID,
                                   generation: layoutKey.generation, secrets: secrets,
                                   expectedEpoch: trustEpoch)
                    joined = grant
                    joined.state = .acknowledged
                    joined.acknowledgement = Data(HMAC<SHA256>.authenticationCode(
                        for: Data("ack".utf8) + nonce,
                        using: SymmetricKey(data: groupSecret))).base64URL
                    try await Self.casWrite(joined, key: key, revision: value.revision,
                                            mailbox: mailbox, generation: layoutKey.generation)
                    return BrowserGroup(anchor: anchor, accountID: accountID, serverID: serverID,
                                        groupSecret: groupSecret, layoutKey: layoutKey)
                }
                try await Self.pause()
            }
            throw RemoteError.expiredPairing
        } catch {
            await Self.cleanupAttempt(mailbox: mailbox, key: key, nonce: nonce.base64URL,
                anchor: anchor, accountID: accountID, serverID: serverID,
                generation: layoutKey.generation)
            throw error
        }
    }

    private static func store(_ groupSecret: Data, createdHere: Bool = false, anchor: String, accountID: UUID, clientID: String,
                              generation: UInt32, secrets: any SecretStore, expectedEpoch: UInt64) throws {
        let account = storageKey(anchor: anchor, accountID: accountID, clientID: clientID)
        try epochs.withUnchanged(account, epoch: expectedEpoch) {
            let old = try secrets.read(account: account).flatMap { try? JSONDecoder().decode(TrustRecord.self, from: $0) }
            if let old, old.groupSecret != groupSecret { throw BrowserTrustError.trustChanged }
            let value = TrustRecord(groupSecret: groupSecret, createdHere: old?.createdHere ?? createdHere, highWater: max(generation, old?.highWater ?? 0))
            try secrets.write(try JSONEncoder().encode(value), account: account)
        }
    }
    private static func requireUnchanged(_ trust: BrowserTrust, initial: BrowserGroup,
                                         expectedExisting: Bool) throws {
        guard let current = try trust.current() else {
            if !expectedExisting { return }
            throw BrowserTrustError.trustChanged
        }
        guard expectedExisting, current.groupSecret == initial.groupSecret,
              current.layoutKey.generation == initial.layoutKey.generation else { throw BrowserTrustError.trustChanged }
    }
    private static func requireNoTrust(_ trust: BrowserTrust) throws {
        guard try trust.current() == nil else { throw BrowserTrustError.trustChanged }
    }
    private static func pause() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }
    private static func storageKey(anchor: String, accountID: UUID, clientID: String) -> String {
        let bytes = Data("MyTerm.BrowserTrust.local.v1\0\(anchor)\0\(accountID.uuidString.lowercased())\0\(clientID)".utf8)
        return "browser-trust:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
    private static func rendezvousKey(anchor: String, accountID: UUID, serverID: String, generation: UInt32) -> String {
        SHA256.hash(data: BrowserGroup.context("rendezvous-index", anchor: anchor, accountID: accountID,
            serverID: serverID) + BrowserGroup.u32(generation)).map { String(format: "%02x", $0) }.joined()
    }
    private static func binding(anchor: String, relay: RelayEndpoint, accountID: UUID, serverID: String,
                                generation: UInt32,
                                nonce: Data, applicant: Curve25519.Signing.PublicKey,
                                approver: Curve25519.Signing.PublicKey,
                                applicantAgreement: P256.KeyAgreement.PublicKey,
                                approverAgreement: P256.KeyAgreement.PublicKey) throws -> EndpointApprovalBinding {
        let digest = SHA256.hash(data: BrowserGroup.context("client-verification.v1", anchor: anchor,
            accountID: accountID, serverID: serverID) + BrowserGroup.u32(generation) + nonce)
        return try EndpointApprovalBinding(accountAnchor: anchor, relay: relay, relayAccountID: accountID,
            rendezvousID: Data(digest).base64URL, applicant: EnrollmentSigningIdentity(applicant),
            approver: EnrollmentSigningIdentity(approver), approverRole: .client,
            applicantAgreementKey: applicantAgreement, approverAgreementKey: approverAgreement)
    }
    private static func wrapKey(_ shared: SharedSecret, binding: EndpointApprovalBinding) -> SymmetricKey {
        let salt = Data(SHA256.hash(data: (try? binding.canonicalBytes()) ?? Data()))
        return shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
            sharedInfo: Data("MyTerm.BrowserTrust.group-wrap.v1".utf8), outputByteCount: 32)
    }
    private static func writeNew(_ record: Rendezvous, key: String, mailbox: any BrowserMailbox,
                                 generation: UInt32) async throws {
        let value = try await mailbox.browserRead(key: key, generation: generation)
        if !value.data.isEmpty {
            guard let prior = try? Self.decodeRendezvous(value.data),
                  prior.state == .failed || prior.state == .acknowledged else {
                throw BrowserTrustError.rendezvousBusy
            }
        }
        try await casWrite(record, key: key, revision: value.revision, mailbox: mailbox, generation: generation)
    }
    private static func casWrite(_ record: Rendezvous, key: String, revision: UInt64,
                                 mailbox: any BrowserMailbox, generation: UInt32) async throws {
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(record)
        guard data.count <= 32 * 1024,
              try await mailbox.browserWrite(key: key, expected: revision, data: data,
                  transient: true, generation: generation) else { throw RemoteError.replayedMessage }
    }
    private static func decodeRendezvous(_ data: Data) throws -> Rendezvous {
        guard data.count <= 32 * 1024 else { throw BrowserTrustError.payloadTooLarge }
        return try JSONDecoder().decode(Rendezvous.self, from: data)
    }
    private static func matches(_ record: Rendezvous, anchor: String, accountID: UUID,
                                serverID: String, generation: UInt32) -> Bool {
        record.anchor == anchor && record.accountID == accountID.uuidString.lowercased() &&
            record.serverID == serverID && record.generation == generation
    }
    private static func randomBytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
    private static func freshCode() throws -> EndpointApprovalCode {
        var generator = SystemRandomNumberGenerator()
        let value = UInt32.random(in: 0..<100_000_000, using: &generator)
        let digits = String(format: "%08u", value)
        guard let code = EndpointApprovalCode(digits) else { throw RemoteError.invalidMessage }
        return code
    }
    private static func cleanupAttempt(mailbox: any BrowserMailbox, key: String, nonce: String,
                                                anchor: String, accountID: UUID, serverID: String,
                                                generation: UInt32) async {
        await Task.detached {
            for _ in 0..<8 {
                guard let value = try? await mailbox.browserRead(key: key, generation: generation),
                      value.generation == generation,
                      var record = try? Self.decodeRendezvous(value.data),
                      Self.matches(record, anchor: anchor, accountID: accountID,
                                   serverID: serverID, generation: generation),
                      record.nonce == nonce else { return }
                if record.state == .failed || record.state == .acknowledged { return }
                record.state = .failed
                guard let data = try? JSONEncoder().encode(record) else { return }
                do {
                    if try await mailbox.browserWrite(key: key, expected: value.revision, data: data,
                                                      transient: true, generation: generation) { return }
                } catch { return }
            }
        }.value
    }
}

private struct TrustRecord: Codable, Sendable {
    let groupSecret: Data
    let createdHere: Bool
    let highWater: UInt32
}

private final class BrowserTrustEpochs: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: UInt64] = [:]

    func value(_ key: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return values[key, default: 0]
    }

    func withLock<T>(_ operation: ([String: UInt64]) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation(values)
    }

    func read<T>(_ key: String, operation: () throws -> T) rethrows -> (UInt64, T) {
        lock.lock()
        defer { lock.unlock() }
        return (values[key, default: 0], try operation())
    }

    func withUnchanged(_ key: String, epoch: UInt64, operation: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard values[key, default: 0] == epoch else { throw BrowserTrustError.trustChanged }
        try operation()
    }

    func forget(_ key: String, operation: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        values[key, default: 0] &+= 1
        try operation()
    }
}
private struct Rendezvous: Codable, Sendable {
    enum State: String, Codable { case offer, join, challenge, proof, grant, acknowledged, failed }
    var state: State
    let anchor: String
    let accountID: String
    let serverID: String
    let generation: UInt32
    let nonce: String
    let initiatorSigning: String
    let initiatorAgreement: String
    var pakeMessage: String
    var peerSigning: String?
    var peerAgreement: String?
    var peerMessage: String?
    var initiatorProof: String?
    var grant: String?
    var acknowledgement: String?
}
