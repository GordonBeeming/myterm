import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

@Test func relayMoveSectionSealingBindsTheSectionAndExactFence() throws {
    let founder = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let sourceKey = Curve25519.Signing.PrivateKey()
    let destinationKey = Curve25519.Signing.PrivateKey()
    let transferKey = P256.KeyAgreement.PrivateKey()
    let source = CloudflareRelayClient.MoveSigningIdentity(origin: "https://source.example.com", signingKey: EnrollmentSigningIdentity(sourceKey.publicKey))
    let destination = CloudflareRelayClient.MoveSigningIdentity(origin: "https://destination.example.com", signingKey: EnrollmentSigningIdentity(destinationKey.publicKey))
    let binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(
        EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(founder.publicKey), authority: EnrollmentSigningIdentity(authority.publicKey)), signer: founder))
    let anchor = binding.anchor
    let sourceId = "e5c488c8-090c-4e9d-aedd-65c1ad59fba9"
    let destinationId = UUID()
    let location = try SignedAccountEnrollment(EnrollmentRelayLocation(account: anchor, sequence: 0, previous: anchor,
        relayOrigin: source.origin, relayAccountId: sourceId), signer: authority)
    let previous = try location.digest(EnrollmentRelayLocation.self)
    let requestId = String(repeating: "1", count: 64)
    let authorizationDigest = String(repeating: "2", count: 64)
    let ticket = try SignedAccountEnrollment(AccountRelayMoveTicket(account: anchor,
        destinationAccountId: destinationId.uuidString.lowercased(), destinationOrigin: destination.origin,
        expiresAt: Int64(Date.now.timeIntervalSince1970 * 1000) + 60_000, previous: previous, requestId: requestId,
        requiredFeatures: ["opaque-account-state-v1"], signingKey: destination.signingKey, sourceOrigin: source.origin,
        transferKey: transferKey.publicKey.x963Representation.base64URL, transferSuite: "HPKE-P256-HKDF-SHA256-AES-256-GCM"), signer: destinationKey)
    let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
    let fence = try SignedAccountEnrollment(AccountRelayMoveSourceFence(account: anchor, authorizationDigest: authorizationDigest,
        pendingOperations: 0, previous: previous, requestId: requestId, sourceAccountId: sourceId,
        sourceOrigin: source.origin, stateRevision: 0, ticketDigest: ticketDigest), signer: sourceKey)
    let sealer = try AccountRelayMoveSealer(ticket: ticket, fence: fence, destination: destination, source: source,
        destinationAccountID: destinationId, binding: binding, location: location, pinnedAnchor: anchor, requestID: requestId)
    let plaintext = Data(#"{"record":null,"version":1}"#.utf8)
    let frame = try sealer.seal(plaintext, as: .currentState)
    #expect(frame.first == 1)
    let length = frame[66..<70].reduce(0) { ($0 << 8) | Int($1) }
    #expect(length == frame.count - 70)
    let aadFields: [String: String] = ["account": anchor, "authorizationDigest": authorizationDigest,
        "destinationAccountId": destinationId.uuidString.lowercased(), "destinationOrigin": destination.origin,
        "fenceDigest": try fence.digest(AccountRelayMoveSourceFence.self), "previous": previous, "requestId": requestId,
        "section": "currentState", "sourceAccountId": sourceId, "sourceOrigin": source.origin, "ticketDigest": ticketDigest]
    let aad = try Data("myterm-account-v1:relay-move-section-aad\u{0}".utf8) + JSONSerialization.data(withJSONObject: aadFields, options: [.sortedKeys, .withoutEscapingSlashes])
    let info = Data("myterm-account-v1:relay-move-section-hpke\u{0}".utf8)
    var recipient = try HPKE.Recipient(privateKey: transferKey, ciphersuite: .P256_SHA256_AES_GCM_256,
        info: info, encapsulatedKey: Data(frame[1..<66]))
    #expect(try recipient.open(Data(frame.dropFirst(70)), authenticating: aad) == plaintext)
    var other = try HPKE.Recipient(privateKey: transferKey, ciphersuite: .P256_SHA256_AES_GCM_256,
        info: info, encapsulatedKey: Data(frame[1..<66]))
    #expect(throws: (any Error).self) {
        try other.open(Data(frame.dropFirst(70)), authenticating: aad + Data([0]))
    }

    let directorySnapshot = Data([1, 2, 3])
    let membership = EnrollmentMembershipCheckpoint(sequence: 0, digest: anchor)
    let directoryReceipt = try SignedAccountEnrollment(DirectoryEpochReceipt(epoch: 1, proposal: DirectoryEpochProposal(
        account: anchor, actor: EnrollmentSigningIdentity(founder.publicKey), expectedEpoch: 0,
        membershipHead: anchor, membershipSequence: 0, recipientsDigest: String(repeating: "d", count: 64),
        snapshotDigest: SHA256.hash(data: directorySnapshot).map { String(format: "%02x", $0) }.joined()
    )), signer: authority)
    let canonical: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
    let receiptObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(directoryReceipt))
    func directorySection(_ snapshot: Data) throws -> Data {
        let publication = try JSONSerialization.data(withJSONObject: [
            "receipt": receiptObject, "snapshot": snapshot.base64EncodedString(),
        ], options: canonical)
        return try JSONSerialization.data(withJSONObject: [
            "records": [["ciphertext": publication.base64URL, "epoch": 1]], "version": 1,
        ], options: canonical)
    }
    let empty = Data(#"{"records":[],"version":1}"#.utf8)
    var sections = Dictionary(uniqueKeysWithValues: AccountRelayMoveSealer.Section.allCases.map { ($0, empty) })
    sections[.currentState] = plaintext
    sections[.membership] = Data(#"{"records":[{}],"version":1}"#.utf8)
    sections[.directory] = try directorySection(directorySnapshot)
    let transfer = try sealer.prepareTransfer(sections, membership: membership)
    #expect(try transfer.directoryReceiptDigest == directoryReceipt.digest(DirectoryEpochReceipt.self))
    func manifest(with stateDigest: String) throws -> AccountRelayMoveManifest {
        let sourceDigest = AccountRelayMoveManifest.RelayStorageDigests(currentState: stateDigest,
            inboxAcknowledgements: SHA256.hash(data: empty).map { String(format: "%02x", $0) }.joined(),
            pendingOperations: SHA256.hash(data: empty).map { String(format: "%02x", $0) }.joined())
        let value = try AccountRelayMoveManifest(account: anchor, authorizationDigest: authorizationDigest,
            chunks: transfer.chunks, fenceDigest: fence.digest(AccountRelayMoveSourceFence.self), membershipHead: anchor,
            membershipSequence: 0, previous: previous, relayStorageDigests: sourceDigest, requestId: requestId,
            sections: transfer.sections, sourceAccountId: sourceId, sourceOrigin: source.origin, ticketDigest: ticketDigest)
        return try SignedAccountEnrollment(value, signer: sourceKey).verify(AccountRelayMoveManifest.self, signer: source.signingKey)
    }
    let stateDigest = SHA256.hash(data: plaintext).map { String(format: "%02x", $0) }.joined()
    #expect(try manifest(with: stateDigest).matches(transfer))
    #expect(try !manifest(with: String(repeating: "0", count: 64)).matches(transfer))
    let vector = transfer.sectionDigests.map { ["kind": $0.kind, "plaintextDigest": $0.plaintextDigest] }
    let transcript = try Data("myterm-account-v1:relay-move-installation-sections\u{0}".utf8) +
        JSONSerialization.data(withJSONObject: vector, options: canonical)
    let expectedSnapshotDigest = SHA256.hash(data: transcript).map { String(format: "%02x", $0) }.joined()
    #expect(transfer.snapshotDigest == expectedSnapshotDigest)
    sections[.directory] = try directorySection(directorySnapshot + Data([4]))
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try sealer.prepareTransfer(sections, membership: membership)
    }
}

@Test func relayMoveContinuationRejectsAnUnrelatedOrRolledBackCheckpoint() throws {
    let founder = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let genesis = EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(founder.publicKey),
        authority: EnrollmentSigningIdentity(authority.publicKey))
    let binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: founder))
    let anchor = binding.anchor
    let source = try SignedAccountEnrollment(EnrollmentRelayLocation(account: anchor, sequence: 0,
        previous: anchor, relayOrigin: "https://source.example.com", relayAccountId: "e5c488c8-090c-4e9d-aedd-65c1ad59fba9"), signer: authority)
    let predecessor = try source.digest(EnrollmentRelayLocation.self)
    let next = EnrollmentRelayLocation(account: anchor, sequence: 1,
        previous: predecessor, relayOrigin: "https://destination.example.com", relayAccountId: "eca6efbb-a4af-40a5-af20-8c34896149be")
    let destination = try SignedAccountEnrollment(next, signer: authority)
    let head = String(repeating: "1", count: 64)
    let directoryDigest = String(repeating: "7", count: 64)
    let snapshotDigest = String(repeating: "8", count: 64)
    let commit = try SignedAccountEnrollment(AccountRelayMoveCommit(account: anchor, directoryReceiptDigest: directoryDigest,
        fenceDigest: String(repeating: "2", count: 64), inboxGeneration: nil, location: destination, manifestDigest: String(repeating: "3", count: 64),
        membershipHead: head, membershipSequence: 3, preparedDigest: String(repeating: "4", count: 64),
        previous: predecessor, requestId: String(repeating: "5", count: 64), snapshotDigest: snapshotDigest,
        ticketDigest: String(repeating: "6", count: 64)), signer: authority)

    let verified = try AccountRelayMoveCommit.verifiedContinuation(commit, following: source, binding: binding,
        pinnedAnchor: anchor, knownMembership: EnrollmentMembershipCheckpoint(sequence: 3, digest: head))
    #expect(verified == next)
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try AccountRelayMoveCommit.verifiedContinuation(commit, following: destination, binding: binding,
            pinnedAnchor: anchor, knownMembership: EnrollmentMembershipCheckpoint(sequence: 3, digest: head))
    }
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try AccountRelayMoveCommit.verifiedContinuation(commit, following: source, binding: binding,
            pinnedAnchor: anchor, knownMembership: EnrollmentMembershipCheckpoint(sequence: 4, digest: head))
    }
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try AccountRelayMoveCommit.verifiedContinuation(commit, following: source, binding: binding,
            pinnedAnchor: anchor, knownMembership: EnrollmentMembershipCheckpoint(sequence: 3, digest: predecessor))
    }

    let relaySigningKey = Curve25519.Signing.PrivateKey()
    let relay = CloudflareRelayClient.MoveSigningIdentity(origin: next.relayOrigin,
        signingKey: EnrollmentSigningIdentity(relaySigningKey.publicKey))
    let substitutedRelay = CloudflareRelayClient.MoveSigningIdentity(origin: next.relayOrigin,
        signingKey: EnrollmentSigningIdentity(founder.publicKey))
    let commitDigest = try commit.digest(AccountRelayMoveCommit.self)
    let locationDigest = try destination.digest(EnrollmentRelayLocation.self)
    func signActivation(directory: String, snapshot: String) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(AccountRelayMoveActivation(account: anchor,
            challenge: Data(repeating: 1, count: 32).base64URL, commitDigest: commitDigest,
            destinationAccountId: next.relayAccountId, destinationOrigin: next.relayOrigin, directoryReceiptDigest: directory,
            expiresAt: 100, inboxGeneration: nil, locationDigest: locationDigest, membershipHead: head, membershipSequence: 3, snapshotDigest: snapshot),
            signer: authority)
    }
    func activationReceipt(for activation: SignedAccountEnrollment, at time: Int64,
                           directory: String, snapshot: String) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(AccountRelayMoveActivation.Receipt(account: anchor, activatedAt: time,
            activationDigest: activation.digest(AccountRelayMoveActivation.self), commitDigest: commitDigest,
            destinationAccountId: next.relayAccountId, destinationOrigin: next.relayOrigin, directoryReceiptDigest: directory,
            inboxGeneration: nil, locationDigest: locationDigest, locationSequence: next.sequence, membershipHead: head, membershipSequence: 3,
            snapshotDigest: snapshot), signer: relaySigningKey)
    }
    let activation = try signActivation(directory: directoryDigest, snapshot: snapshotDigest)
    let activated = try activationReceipt(for: activation, at: 99, directory: directoryDigest, snapshot: snapshotDigest)
    #expect(try AccountRelayMoveActivation.verify(activation, receipt: activated, commit: commit,
        destination: relay, binding: binding, pinnedAnchor: anchor) == next)
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try AccountRelayMoveActivation.verify(activation, receipt: activated, commit: commit,
            destination: substitutedRelay, binding: binding, pinnedAnchor: anchor)
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayMoveActivation.verify(activation, receipt: activationReceipt(for: activation, at: 100,
            directory: directoryDigest, snapshot: snapshotDigest), commit: commit,
            destination: relay, binding: binding, pinnedAnchor: anchor)
    }
    let substituted = String(repeating: "9", count: 64)
    for (directory, snapshot) in [(substituted, snapshotDigest), (directoryDigest, substituted)] {
        let authorization = try signActivation(directory: directory, snapshot: snapshot)
        let acknowledgement = try activationReceipt(for: authorization, at: 99, directory: directory, snapshot: snapshot)
        #expect(throws: AccountEnrollmentError.invalidArtifact) {
            try AccountRelayMoveActivation.verify(authorization, receipt: acknowledgement, commit: commit,
                destination: relay, binding: binding, pinnedAnchor: anchor)
        }
    }
}
