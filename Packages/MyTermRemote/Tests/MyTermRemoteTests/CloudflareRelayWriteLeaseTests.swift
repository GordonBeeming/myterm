import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

@Test func relayWriteLeaseOfferRequiresPinnedKeyLocationAndAbsoluteDeadline() throws {
    let worker = Curve25519.Signing.PrivateKey()
    let identity = EnrollmentSigningIdentity(worker.publicKey)
    let issuedAt: Int64 = 1_800_000_000_000
    let location = RelayWriteLeaseLocation(
        account: String(repeating: "a", count: 64), locationDigest: String(repeating: "b", count: 64),
        locationSequence: 2, relayAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49",
        relayOrigin: "https://relay.example"
    )
    let challenge = Data(repeating: 13, count: 32).base64URL

    func offer(_ location: RelayWriteLeaseLocation, deadline: Int64) throws -> SignedAccountEnrollment {
        let bytes = Data("""
        {"account":"\(location.account)","challenge":"\(challenge)","expiresAt":\(issuedAt + 60_000),"issuedAt":\(issuedAt),"leaseExpiresAt":\(deadline),"locationDigest":"\(location.locationDigest)","locationSequence":\(location.locationSequence),"relayAccountId":"\(location.relayAccountId)","relayOrigin":"\(location.relayOrigin)"}
        """.utf8)
        let domain = Data("myterm-account-v1:relay-write-lease-offer\u{0}".utf8)
        let envelope = try JSONSerialization.data(withJSONObject: [
            "statement": bytes.base64URL, "signature": worker.signature(for: domain + bytes).base64URL,
        ])
        return try JSONDecoder().decode(SignedAccountEnrollment.self, from: envelope)
    }

    let valid = try offer(location, deadline: issuedAt + 600_000)
    #expect(try location.verifyOffer(valid, signer: identity, now: issuedAt + 1).leaseExpiresAt == issuedAt + 600_000)
    #expect(throws: (any Error).self) {
        try location.verifyOffer(valid, signer: identity, now: issuedAt + 60_000)
    }
    #expect(throws: (any Error).self) {
        try location.verifyOffer(valid, signer: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey),
                                 now: issuedAt + 1)
    }
    #expect(throws: (any Error).self) {
        try location.verifyOffer(offer(location, deadline: issuedAt + 600_001), signer: identity, now: issuedAt + 1)
    }

    let moved = RelayWriteLeaseLocation(account: location.account, locationDigest: location.locationDigest,
        locationSequence: 3, relayAccountId: location.relayAccountId, relayOrigin: location.relayOrigin)
    #expect(throws: (any Error).self) {
        try location.verifyOffer(offer(moved, deadline: issuedAt + 600_000), signer: identity, now: issuedAt + 1)
    }
}

@Test func relayWriteLeaseAdoptionBindsExactChallengeAndTimeWindow() throws {
    let worker = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let workerIdentity = EnrollmentSigningIdentity(worker.publicKey)
    let scope = RelayWriteLeaseLocation(
        account: String(repeating: "a", count: 64), locationDigest: String(repeating: "b", count: 64),
        locationSequence: 0, relayAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49", relayOrigin: "https://relay.example"
    )
    let expiresAt: Int64 = 1_800_000_060_000
    let challenge = Data(repeating: 13, count: 32).base64URL
    let request = RelayWriteLeaseAdoptionRequest(account: scope.account, challenge: challenge, expiresAt: expiresAt,
        leaseProtocol: 1, locationDigest: scope.locationDigest, locationSequence: scope.locationSequence,
        relayAccountId: scope.relayAccountId, relayOrigin: scope.relayOrigin)
    let signedRequest = try SignedAccountEnrollment(request, signer: authority)
    let verified = try scope.verifyAdoptionRequest(signedRequest, signer: EnrollmentSigningIdentity(authority.publicKey))

    let refreshed = RelayWriteLeaseAdoptionRequest(account: scope.account, challenge: challenge,
        expiresAt: expiresAt + 120_000, leaseProtocol: 1, locationDigest: scope.locationDigest,
        locationSequence: scope.locationSequence, relayAccountId: scope.relayAccountId, relayOrigin: scope.relayOrigin)
    let latest = try scope.verifyAdoptionRefresh(SignedAccountEnrollment(refreshed, signer: authority),
        signer: EnrollmentSigningIdentity(authority.publicKey), original: verified)

    func receipt(adoptedAt: Int64, challenge: String) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(RelayWriteLeaseAdoption(account: scope.account, adoptedAt: adoptedAt,
            challenge: challenge, leaseProtocol: 1, locationDigest: scope.locationDigest,
            locationSequence: scope.locationSequence, relayAccountId: scope.relayAccountId,
            relayOrigin: scope.relayOrigin), signer: worker)
    }

    try scope.verifyAdoption(receipt(adoptedAt: expiresAt - 1, challenge: challenge), signer: workerIdentity, request: verified)
    try scope.verifyAdoption(receipt(adoptedAt: expiresAt - 1, challenge: challenge), signer: workerIdentity,
                             request: verified, refresh: latest)
    try scope.verifyAdoption(receipt(adoptedAt: refreshed.expiresAt - 1, challenge: challenge), signer: workerIdentity,
                             request: verified, refresh: latest)
    #expect(throws: (any Error).self) {
        try scope.verifyAdoption(receipt(adoptedAt: expiresAt - 60_001, challenge: challenge), signer: workerIdentity,
                                 request: verified, refresh: latest)
    }
    #expect(throws: (any Error).self) {
        try scope.verifyAdoption(receipt(adoptedAt: refreshed.expiresAt, challenge: challenge), signer: workerIdentity,
                                 request: verified, refresh: latest)
    }
    #expect(throws: (any Error).self) {
        try scope.verifyAdoption(receipt(adoptedAt: expiresAt, challenge: challenge), signer: workerIdentity, request: verified)
    }
    #expect(throws: (any Error).self) {
        try scope.verifyAdoption(receipt(adoptedAt: expiresAt - 1, challenge: Data(repeating: 14, count: 32).base64URL),
                                 signer: workerIdentity, request: verified)
    }
}

#if os(macOS)
@Test func relayWriteLeaseRecoveryStopRequiresTheSelectedLocationAndAuthority() throws {
    let authority = Curve25519.Signing.PrivateKey()
    let location = RelayWriteLeaseLocation(account: String(repeating: "a", count: 64),
        locationDigest: String(repeating: "b", count: 64), locationSequence: 2,
        relayAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49", relayOrigin: "https://relay.example")
    let stop = RelayWriteLeaseStop(account: location.account, deadline: 1_800_000_600_000,
        locationDigest: location.locationDigest, locationSequence: location.locationSequence,
        relayAccountId: location.relayAccountId, relayOrigin: location.relayOrigin,
        requestId: String(repeating: "c", count: 64), stoppedAt: 1_800_000_000_000,
        ticketDigest: String(repeating: "d", count: 64))
    let signed = try SignedAccountEnrollment(stop, signer: authority)
    let identity = EnrollmentSigningIdentity(authority.publicKey)
    #expect(try RelayWriteLeaseStop.verify(signed, location: location, signer: identity).ticketDigest == stop.ticketDigest)

    let successor = RelayWriteLeaseLocation(account: location.account, locationDigest: location.locationDigest,
        locationSequence: 3, relayAccountId: location.relayAccountId, relayOrigin: location.relayOrigin)
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try RelayWriteLeaseStop.verify(signed, location: successor, signer: identity)
    }
    #expect(throws: (any Error).self) {
        try RelayWriteLeaseStop.verify(signed, location: location,
            signer: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey))
    }
}

@Test func relayWriteLeaseRecoveryWaitDecodesTheNativeAuthorityStates() throws {
    func decode(_ body: String) throws -> RelayWriteLeaseRecoveryWait {
        try JSONDecoder().decode(RelayWriteLeaseRecoveryWait.self, from: Data(body.utf8))
    }
    #expect(try decode(#"{"state":"waiting","remainingMs":42}"#) == .waiting(remainingMilliseconds: 42))
    #expect(try decode(#"{"state":"minimum-elapsed"}"#) == .minimumElapsed)
    #expect(try decode(#"{"state":"clock-unavailable"}"#) == .clockUnavailable)
    #expect(throws: (any Error).self) { try decode(#"{"state":"waiting","remainingMs":0}"#) }
}

@Test func relayWriteLeaseRecoveryRenewalUsesTheExactOriginalTicket() throws {
    let destination = Curve25519.Signing.PrivateKey()
    let identity = CloudflareRelayClient.MoveSigningIdentity(origin: "https://destination.example",
        signingKey: EnrollmentSigningIdentity(destination.publicKey))
    let account = UUID()
    let anchor = String(repeating: "a", count: 64)
    let predecessor = String(repeating: "b", count: 64)
    let request = String(repeating: "c", count: 64)
    let transferKey = P256.KeyAgreement.PrivateKey().publicKey.x963Representation.base64URL
    func signedTicket(expiresAt: Int64) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(AccountRelayMoveTicket(account: anchor,
            destinationAccountId: account.uuidString.lowercased(), destinationOrigin: identity.origin,
            expiresAt: expiresAt, previous: predecessor, requestId: request, requiredFeatures: ["opaque-account-state-v1"],
            signingKey: identity.signingKey, sourceOrigin: "https://source.example",
            transferKey: transferKey, transferSuite: "HPKE-P256-HKDF-SHA256-AES-256-GCM"), signer: destination)
    }
    let original = try signedTicket(expiresAt: 1_800_000_050_000)
    let stop = RelayWriteLeaseStop(account: anchor, deadline: 1_800_000_600_000, locationDigest: predecessor,
        locationSequence: 0, relayAccountId: UUID().uuidString.lowercased(), relayOrigin: "https://source.example",
        requestId: request, stoppedAt: 1_800_000_000_000, ticketDigest: try original.digest(AccountRelayMoveTicket.self))
    let offer = try stop.verifyOriginalTicket(original, destination: identity, accountID: account)
    #expect(offer.requiredFeatures == ["opaque-account-state-v1"])

    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try stop.verifyOriginalTicket(signedTicket(expiresAt: offer.expiresAt + 1), destination: identity, accountID: account)
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try stop.verifyOriginalTicket(original, destination: identity, accountID: UUID())
    }
    let rotated = CloudflareRelayClient.MoveSigningIdentity(origin: identity.origin,
        signingKey: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey))
    #expect(throws: (any Error).self) {
        try stop.verifyOriginalTicket(original, destination: rotated, accountID: account)
    }
}

@Test(arguments: [true, false])
func relayWriteLeaseAcknowledgementRenewsOnlyWhenRequired(needsLease: Bool) async throws {
    var attempts: [String] = []
    try await CloudflareRelayWriteLeaseClient.acknowledgeWithLease(acknowledge: {
        attempts.append("acknowledge")
        if needsLease, attempts.count == 1 { throw RelayWriteLeaseRequired() }
    }, renew: {
        attempts.append("renew")
        return 1
    })
    #expect(attempts == (needsLease ? ["acknowledge", "renew", "acknowledge"] : ["acknowledge"]))
}

@Test func relayWriteLeaseAcknowledgementLeavesOtherConflictsUntouched() async throws {
    await #expect(throws: RemoteError.server(status: 409)) {
        try await CloudflareRelayWriteLeaseClient.acknowledgeWithLease(acknowledge: {
            throw RemoteError.server(status: 409)
        }, renew: {
            Issue.record("A different conflict must not request a write lease")
            return nil
        })
    }
}

@Test(arguments: [true, false])
func relayWriteLeaseAdoptionRetriesLatestProofAndRefreshesOnlyExpiredConflict(expired: Bool) async throws {
    let signer = Curve25519.Signing.PrivateKey()
    let now = Int64(Date().timeIntervalSince1970 * 1_000)
    let challenge = Data(repeating: 13, count: 32).base64URL
    let scope = RelayWriteLeaseLocation(account: String(repeating: "a", count: 64),
        locationDigest: String(repeating: "b", count: 64), locationSequence: 0,
        relayAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49", relayOrigin: "https://relay.example")
    func signedRequest(expiresAt: Int64) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(RelayWriteLeaseAdoptionRequest(account: scope.account, challenge: challenge,
            expiresAt: expiresAt, leaseProtocol: 1, locationDigest: scope.locationDigest,
            locationSequence: scope.locationSequence, relayAccountId: scope.relayAccountId, relayOrigin: scope.relayOrigin),
            signer: signer)
    }
    let original = try signedRequest(expiresAt: now - 120_000)
    let previous = try signedRequest(expiresAt: expired ? now - 60_000 : now + 60_000)
    let refreshed = try signedRequest(expiresAt: now + 120_000)
    var submitted: [SignedAccountEnrollment] = []
    var refreshCount = 0
    var conflict = true

    func submit() async throws {
        try await CloudflareRelayWriteLeaseClient.submitAdoption(pending: original, latestRefresh: previous, begin: {
            Issue.record("The persisted adoption must retain its challenge")
            throw RemoteError.invalidResponse
        }, refresh: { retained, replaced in
            #expect(retained == original)
            #expect(replaced == previous)
            refreshCount += 1
            return refreshed
        }, complete: { retained, current in
            #expect(retained == original)
            let current = try #require(current)
            submitted.append(current)
            if conflict, current == previous { throw RemoteError.server(status: 409) }
        })
    }

    if expired {
        try await submit()
        #expect(submitted == [previous, refreshed])
        #expect(refreshCount == 1)
    } else {
        await #expect(throws: RemoteError.server(status: 409)) { try await submit() }
        conflict = false
        try await submit()
        #expect(submitted == [previous, previous])
        #expect(refreshCount == 0)
    }
}

@Test(arguments: [RemoteError.server(status: 409), .server(status: 404), .authenticationRequired])
func relayWriteLeaseOfferRetriesOnlyConflictWithExactInstalledGrant(error: RemoteError) async throws {
    let authority = Curve25519.Signing.PrivateKey()
    let worker = Curve25519.Signing.PrivateKey()
    let key = EnrollmentSigningIdentity(worker.publicKey)
    let account = String(repeating: "a", count: 64)
    let location = String(repeating: "b", count: 64)
    let scope = RelayWriteLeaseLocation(account: account, locationDigest: location, locationSequence: 0,
        relayAccountId: "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49", relayOrigin: "https://relay.example")
    let issuedAt = Int64(Date().timeIntervalSince1970 * 1_000)
    let offer = RelayWriteLeaseOffer(account: account, challenge: Data(repeating: 12, count: 32).base64URL,
        expiresAt: issuedAt + 60_000, issuedAt: issuedAt, leaseExpiresAt: issuedAt + 600_000, locationDigest: location,
        locationSequence: 0, relayAccountId: scope.relayAccountId, relayOrigin: scope.relayOrigin)
    let signedOffer = try SignedAccountEnrollment(offer, signer: worker)
    let expiredAt: Int64 = 1_700_000_000_000
    let lease = RelayWriteLeaseGrant(account: account, expiresAt: expiredAt, locationDigest: location,
        locationSequence: 0, offerDigest: String(repeating: "d", count: 64),
        relayAccountId: scope.relayAccountId, relayOrigin: scope.relayOrigin, renewal: 7)
    let proof = try SignedAccountEnrollment(lease, signer: authority)
    let verified = try scope.verifyLease(proof, signer: EnrollmentSigningIdentity(authority.publicKey))
    var offerCalls = 0
    var installs = 0

    func fetch() async throws -> RelayWriteLeaseWorkerOffer {
        try await CloudflareRelayWriteLeaseClient.offerRecoveringWitness(proof: proof, grant: verified, offer: {
            offerCalls += 1
            if offerCalls == 1 { throw error }
            return RelayWriteLeaseWorkerOffer(offer: signedOffer, signingKey: key, renewal: 7, expiresAt: expiredAt)
        }, install: { replay in
            #expect(replay == proof)
            installs += 1
            return RelayWriteLeaseInstallation(expiresAt: expiredAt, renewal: 7)
        })
    }

    if error == .server(status: 409) {
        let recovered = try await fetch()
        #expect(recovered.offer == signedOffer)
        #expect(offerCalls == 2)
        #expect(installs == 1)
    } else {
        await #expect(throws: error) { try await fetch() }
        #expect(offerCalls == 1)
        #expect(installs == 0)
    }
}
#endif
