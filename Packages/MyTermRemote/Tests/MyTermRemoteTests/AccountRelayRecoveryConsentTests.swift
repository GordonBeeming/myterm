import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

#if os(macOS)
@Test func relayMoveRecoverySealingBindsConsentFenceTicketAndInnerBytes() throws {
    typealias Section = AccountRelayMoveSealer.Section
    let recipientKey = P256.KeyAgreement.PrivateKey()
    let destinationKey = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let actor = Curve25519.Signing.PrivateKey()
    let account = String(repeating: "a", count: 64)
    let predecessor = String(repeating: "b", count: 64)
    let request = String(repeating: "c", count: 64)
    let source = "https://source.example"
    let now = Int64(Date.now.timeIntervalSince1970 * 1_000)
    let ticket = try SignedAccountEnrollment(AccountRelayMoveTicket(account: account,
        destinationAccountId: UUID().uuidString.lowercased(), destinationOrigin: "https://destination.example",
        expiresAt: now + 60_000, previous: predecessor, requestId: request,
        requiredFeatures: ["opaque-account-state-v1"], signingKey: EnrollmentSigningIdentity(destinationKey.publicKey),
        sourceOrigin: source, transferKey: recipientKey.publicKey.x963Representation.base64URL,
        transferSuite: "HPKE-P256-HKDF-SHA256-AES-256-GCM"), signer: destinationKey)
    let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
    let relayAccountId = UUID().uuidString.lowercased()
    let stop = try SignedAccountEnrollment(RelayWriteLeaseStop(account: account, deadline: now - 120_000,
        locationDigest: predecessor, locationSequence: 1, relayAccountId: relayAccountId, relayOrigin: source,
        requestId: request, stoppedAt: now - 130_000, ticketDigest: ticketDigest), signer: authority)
    let fence = try SignedAccountEnrollment(AccountRelayRecoveryWriteFence(account: account,
        deadline: now - 120_000, fencedAt: now - 1, locationDigest: predecessor, locationSequence: 1,
        relayAccountId: relayAccountId, relayOrigin: source, requestId: request,
        stopDigest: try stop.digest(RelayWriteLeaseStop.self), ticketDigest: ticketDigest), signer: authority)
    let fenceDigest = try fence.digest(AccountRelayRecoveryWriteFence.self)
    let sections: [Section: Data] = [
        .directory: Data([0, 42, 255]), .enrollmentAllocations: Data("allocations".utf8),
        .membership: Data("membership".utf8), .relayConfiguration: Data("configuration".utf8),
    ]
    let checkpoint = EnrollmentMembershipCheckpoint(sequence: 1, digest: String(repeating: "e", count: 64))
    let artifacts = try sections.map { section, bytes in
        try AccountRelayRecoveryManifest.Artifact(section: section, bytes: bytes, provenanceDigest: checkpoint.digest)
    }
    let manifest = try AccountRelayRecoveryManifest(account: account, ticketDigest: ticketDigest,
        membershipCheckpoint: checkpoint, artifacts: artifacts)
    let manifestDigest = try manifest.validatedDigest()
    let consent = try AccountRelayRecoveryConsent.sign(manifest: manifest, verifiedFenceDigest: fenceDigest,
        acceptsPossibleLossOfNewerUpdates: true, signer: actor)

    // Exercise the sealer with the manifest digest the authority would verify.
    let prepared = PreparedRelayRecoveryManifest(manifest: manifest, sections: sections)
    let transfer = try AccountRelayRecoveryTransfer.seal(prepared, consent: consent, fence: fence, stop: stop, ticket: ticket,
        verifiedManifestDigest: manifestDigest)
    #expect(try transfer.stop.digest(RelayWriteLeaseStop.self) == stop.digest(RelayWriteLeaseStop.self))
    let offer = try ticket.read(AccountRelayMoveTicket.self)
    let receipt = try AccountRelayRecoveryPrepared(account: account, consentDigest: consent.digest(AccountRelayRecoveryConsent.self),
        destinationAccountId: offer.destinationAccountId, destinationOrigin: offer.destinationOrigin,
        directoryReceiptDigest: checkpoint.digest, expiresAt: offer.expiresAt, fenceDigest: fenceDigest,
        inboxGeneration: manifest.inboxGeneration, manifestDigest: manifestDigest, membershipHead: checkpoint.digest,
        membershipSequence: checkpoint.sequence, previous: predecessor, requestId: request,
        snapshotDigest: manifest.installationSnapshotDigest(), ticketDigest: ticketDigest)
    try transfer.verifyPrepared(SignedAccountEnrollment(receipt, signer: destinationKey), ticket: offer)
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try transfer.verifyPrepared(SignedAccountEnrollment(receipt, signer: actor), ticket: offer)
    }
    #expect(Set(transfer.sealedSections.keys) == Set(sections.keys))
    let frame = try #require(transfer.sealedSections[.directory])
    #expect(frame.first == 1)
    #expect(frame[66..<70].reduce(0) { ($0 << 8) | Int($1) } == frame.count - 70)
    var context = ["consentDigest": try consent.digest(AccountRelayRecoveryConsent.self), "fenceDigest": fenceDigest,
        "manifestDigest": manifestDigest, "section": "directory", "ticketDigest": ticketDigest]
    func open(_ fields: [String: String]) throws -> Data {
        let aad = try Data("myterm-account-v1:relay-move-recovery-section-aad\u{0}".utf8)
            + JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
        var recipient = try HPKE.Recipient(privateKey: recipientKey, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: Data("myterm-account-v1:relay-move-recovery-section-hpke\u{0}".utf8),
            encapsulatedKey: Data(frame[1..<66]))
        return try recipient.open(Data(frame.dropFirst(70)), authenticating: aad)
    }
    #expect(try open(context) == sections[.directory])
    context["section"] = "membership"
    #expect(throws: (any Error).self) { try open(context) }
    context["section"] = "directory"
    context["fenceDigest"] = predecessor
    #expect(throws: (any Error).self) { try open(context) }

    var modified = sections
    modified[.directory] = Data([0, 43, 255])
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryTransfer.seal(.init(manifest: manifest, sections: modified), consent: consent,
            fence: fence, stop: stop, ticket: ticket, verifiedManifestDigest: manifestDigest)
    }
    let substitutedFence = try SignedAccountEnrollment(AccountRelayRecoveryWriteFence(account: account,
        deadline: now - 120_000, fencedAt: now - 2, locationDigest: predecessor, locationSequence: 1,
        relayAccountId: relayAccountId, relayOrigin: source, requestId: request,
        stopDigest: try stop.digest(RelayWriteLeaseStop.self), ticketDigest: ticketDigest), signer: authority)
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryTransfer.seal(prepared, consent: consent,
            fence: substitutedFence, stop: stop, ticket: ticket, verifiedManifestDigest: manifestDigest)
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryTransfer.seal(prepared, consent: consent,
            fence: fence, stop: ticket, ticket: ticket, verifiedManifestDigest: manifestDigest)
    }
}
#endif

@Test func relayMoveRecoveryConsentBindsExactBytesProvenanceAndScope() throws {
    let account = String(repeating: "a", count: 64)
    let ticket = String(repeating: "b", count: 64)
    let fence = String(repeating: "c", count: 64)
    let provenance = String(repeating: "d", count: 64)
    let checkpoint = EnrollmentMembershipCheckpoint(sequence: 1, digest: provenance)
    let signer = Curve25519.Signing.PrivateKey()
    let actor = EnrollmentSigningIdentity(signer.publicKey)
    let originalBytes = Data("directory bytes".utf8)
    func artifacts(directory: Data, directoryProvenance: String) throws -> [AccountRelayRecoveryManifest.Artifact] {
        try [
            .init(section: .directory, bytes: directory, provenanceDigest: directoryProvenance),
            .init(section: .membership, bytes: Data("membership".utf8), provenanceDigest: provenance),
            .init(section: .relayConfiguration, bytes: Data("configuration".utf8), provenanceDigest: provenance),
            .init(section: .enrollmentAllocations, bytes: Data("allocations".utf8), provenanceDigest: provenance),
        ]
    }
    let included = try artifacts(directory: originalBytes, directoryProvenance: provenance)
    let manifest = try AccountRelayRecoveryManifest(account: account, ticketDigest: ticket,
        membershipCheckpoint: checkpoint, artifacts: included)
    #expect(try manifest.validatedDigest() == "b5c7ce3746d1c15a5faeb9fc05db14d29487fb998b5f77d9c217d530919315a1")
    #expect(try manifest.installationSnapshotDigest() == "df3ff9eb4f3ca9e108255baeaf25c33b242c4da1501ddcb2a19025f529ea32f1")
    #expect(manifest.inboxGeneration == "3c32119d9be3269a749f7e66ba077c2e32fad90b149aff49d51abefce8459094")
    #expect(manifest.omittedSections == ["currentState", "inboxAcknowledgements", "pendingOperations", "routingProjection"])
    #expect(included[0].matches(originalBytes))
    #expect(!included[0].matches(Data("directory bytez".utf8)))
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryConsent.sign(manifest: manifest, verifiedFenceDigest: fence,
            acceptsPossibleLossOfNewerUpdates: false, signer: signer)
    }
    let signed = try AccountRelayRecoveryConsent.sign(manifest: manifest, verifiedFenceDigest: fence,
        acceptsPossibleLossOfNewerUpdates: true, signer: signer)
    try AccountRelayRecoveryConsent.verify(signed, manifest: manifest, verifiedFenceDigest: fence, approvedActor: actor)

    let differentBytes = try artifacts(directory: Data("directory bytez".utf8), directoryProvenance: provenance)
    let differentProvenance = try artifacts(directory: originalBytes, directoryProvenance: ticket)
    let recoveredState = try AccountRelayRecoveryManifest.Artifact(section: .currentState,
        bytes: Data("cached state".utf8), provenanceDigest: provenance)
    let changes = try [
        AccountRelayRecoveryManifest(account: account, ticketDigest: ticket, membershipCheckpoint: checkpoint, artifacts: differentBytes),
        AccountRelayRecoveryManifest(account: account, ticketDigest: ticket, membershipCheckpoint: checkpoint, artifacts: differentProvenance),
        AccountRelayRecoveryManifest(account: account, ticketDigest: ticket, membershipCheckpoint: checkpoint,
            artifacts: included + [recoveredState]),
        AccountRelayRecoveryManifest(account: account, ticketDigest: fence, membershipCheckpoint: checkpoint, artifacts: included),
        AccountRelayRecoveryManifest(account: account, ticketDigest: ticket,
            membershipCheckpoint: .init(sequence: 2, digest: fence), artifacts: included),
    ]
    for changed in changes {
        #expect(throws: AccountEnrollmentError.invalidArtifact) {
            try AccountRelayRecoveryConsent.verify(signed, manifest: changed, verifiedFenceDigest: fence, approvedActor: actor)
        }
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryConsent.verify(signed, manifest: manifest, verifiedFenceDigest: ticket, approvedActor: actor)
    }
    #expect(throws: (any Error).self) {
        try AccountRelayRecoveryConsent.verify(signed, manifest: manifest, verifiedFenceDigest: fence,
            approvedActor: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey))
    }
    let oldInbox = try AccountRelayRecoveryManifest.Artifact(section: .pendingOperations,
        bytes: Data("old inbox".utf8), provenanceDigest: provenance)
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try AccountRelayRecoveryManifest(account: account, ticketDigest: ticket, membershipCheckpoint: checkpoint,
            artifacts: included + [oldInbox])
    }
}
