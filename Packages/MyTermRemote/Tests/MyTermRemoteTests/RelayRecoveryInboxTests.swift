import CryptoKit
import Foundation
import Testing
@testable import MyTermRemote

@Test func recoveryInboxFrameMatchesTheRustAndWorkerSignature() throws {
    let issuer = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
    let target = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x22, count: 32))
    let message = try RelayRecoveryInboxGeneration.transcript(
        account: String(repeating: "a", count: 64), generation: String(repeating: "b", count: 64),
        operationID: Data(repeating: 0x33, count: 16), issuer: EnrollmentSigningIdentity(issuer.publicKey).id,
        target: EnrollmentSigningIdentity(target.publicKey).id, expiresAt: 2_000_000_000_000, ciphertext: Data([0, 42, 255]))
    let signature = try #require(Data(base64Encoded: "oj9KqeLEfU5ro6Ae+zvytBSWhmmI8YhWvTLqZVhXdw5g4IKNFKCriN++WPyxx40TZNPhXCFiytOXgqvMwr2jCQ=="))
    #expect(issuer.publicKey.isValidSignature(signature, for: message))
}

@Test func recoveryInboxVerifiesTheSelectedLocationAndRejectsStaleOperations() throws {
    let founder = Curve25519.Signing.PrivateKey()
    let authority = Curve25519.Signing.PrivateKey()
    let issuer = try CloudflareRelayEndpointKey(rawRepresentation: founder.rawRepresentation)
    let target = CloudflareRelayEndpointKey()
    let approvedIssuer = EnrollmentSigningIdentity(founder.publicKey)
    let genesis = try SignedAccountEnrollment(EnrollmentAccountGenesis(firstClient: approvedIssuer,
        authority: EnrollmentSigningIdentity(authority.publicKey)), signer: founder)
    let binding = try EnrollmentAccountGenesis.binding(from: genesis)
    let source = try SignedAccountEnrollment(EnrollmentRelayLocation(account: binding.anchor, sequence: 0,
        previous: binding.anchor, relayOrigin: "https://source.example",
        relayAccountId: "e5c488c8-090c-4e9d-aedd-65c1ad59fba9"), signer: authority)
    let previous = try source.digest(EnrollmentRelayLocation.self)
    let origin = "https://destination.example"
    let destination = "2f1ea617-e8b2-4d07-ad9e-0c46b5fd5b49"
    let location = try SignedAccountEnrollment(EnrollmentRelayLocation(account: binding.anchor, sequence: 1,
        previous: previous, relayOrigin: origin, relayAccountId: destination), signer: authority)
    let otherLocation = try SignedAccountEnrollment(EnrollmentRelayLocation(account: binding.anchor, sequence: 2,
        previous: previous, relayOrigin: origin, relayAccountId: destination), signer: authority)
    func commit(_ ticket: String) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(AccountRelayRecoveryCommit(account: binding.anchor, consentDigest: previous,
            directoryReceiptDigest: previous, fenceDigest: previous,
            inboxGeneration: AccountRelayRecoveryManifest.inboxGeneration(for: ticket), location: location,
            manifestDigest: previous, membershipHead: previous, membershipSequence: 1, preparedDigest: previous,
            previous: previous, requestId: previous, snapshotDigest: previous, ticketDigest: ticket), signer: authority)
    }
    let currentCommit = try commit(String(repeating: "b", count: 64))
    let oldCommit = try commit(String(repeating: "c", count: 64))
    let scope = try RelayRecoveryInboxGeneration(commit: currentCommit, selectedLocation: location, binding: binding,
        pinnedAnchor: binding.anchor)
    let priorScope = try RelayRecoveryInboxGeneration(commit: oldCommit, selectedLocation: location, binding: binding,
        pinnedAnchor: binding.anchor)
    let destinationKey = Curve25519.Signing.PrivateKey()
    let identity = CloudflareRelayClient.MoveSigningIdentity(origin: origin, signingKey: EnrollmentSigningIdentity(destinationKey.publicKey))
    let commitDigest = try currentCommit.digest(AccountRelayRecoveryCommit.self)
    let locationDigest = try location.digest(EnrollmentRelayLocation.self)
    let approval = AccountRelayMoveActivation(account: binding.anchor, challenge: Data(repeating: 5, count: 32).base64URL,
        commitDigest: commitDigest, destinationAccountId: destination, destinationOrigin: origin, directoryReceiptDigest: previous,
        expiresAt: 2_000_000_000_000, inboxGeneration: nil, locationDigest: locationDigest, membershipHead: previous,
        membershipSequence: 1, snapshotDigest: previous)
    let activation = try SignedAccountEnrollment(AccountRelayRecoveryActivation(activation: approval,
        inboxGeneration: scope.generation), signer: authority)
    func received(generation: String, signer: Curve25519.Signing.PrivateKey) throws -> CloudflareRelayClient.RecoveryContinuation {
        let receipt = try SignedAccountEnrollment(AccountRelayRecoveryActivation.Receipt(account: binding.anchor,
            activatedAt: approval.expiresAt - 1, activationDigest: activation.digest(AccountRelayRecoveryActivation.self),
            commitDigest: commitDigest, destinationAccountId: destination, destinationOrigin: origin,
            directoryReceiptDigest: previous, inboxGeneration: generation, locationDigest: locationDigest, locationSequence: 1,
            membershipHead: previous, membershipSequence: 1, snapshotDigest: previous), signer: signer)
        return CloudflareRelayClient.RecoveryContinuation(commit: currentCommit, activation: activation, activationReceipt: receipt)
    }
    let bundle = try received(generation: scope.generation, signer: destinationKey)
    let cachedMembership = EnrollmentMembershipCheckpoint(sequence: 0, digest: binding.anchor)
    let verified = try bundle.verify(following: source, destination: identity, binding: binding,
        pinnedAnchor: binding.anchor, knownMembership: cachedMembership)
    #expect(verified.inbox.generation == scope.generation)
    #expect(verified.location.relayAccountId == destination)
    #expect(verified.signedLocation == location)
    #expect(verified.evidence == bundle)
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try bundle.verify(following: otherLocation, destination: identity, binding: binding,
            pinnedAnchor: binding.anchor, knownMembership: cachedMembership)
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try received(generation: priorScope.generation, signer: destinationKey).verify(following: source, destination: identity,
            binding: binding, pinnedAnchor: binding.anchor, knownMembership: cachedMembership)
    }
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try received(generation: scope.generation, signer: founder).verify(following: source, destination: identity,
            binding: binding, pinnedAnchor: binding.anchor, knownMembership: cachedMembership)
    }
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try RelayRecoveryInboxGeneration(commit: currentCommit, selectedLocation: otherLocation, binding: binding,
            pinnedAnchor: binding.anchor)
    }
    let operation = Data(repeating: 4, count: 16)
    let expiry = Int64(Date.now.timeIntervalSince1970 * 1_000) + 60_000
    let ciphertext = Data([0, 42, 255])
    let submission = try scope.prepareSubmission(ciphertext, operationID: operation, target: target.endpointID, expiresAt: expiry, issuer: issuer)
    let restored = try JSONDecoder().decode(RelayRecoveryInboxSubmission.self, from: JSONEncoder().encode(submission))
    #expect(restored == submission)
    let entry = CloudflareRelayClient.PendingOperation(operationID: operation, issuerEndpointID: issuer.endpointID,
        expiresAt: expiry, ciphertext: restored.frame)
    #expect(try scope.verify(entry, target: target, approvedIssuer: approvedIssuer) == ciphertext)
    let predecessor = try location.digest(EnrollmentRelayLocation.self)
    let successor = try SignedAccountEnrollment(EnrollmentRelayLocation(account: binding.anchor, sequence: 2,
        previous: predecessor, relayOrigin: "https://another.example",
        relayAccountId: "eca6efbb-a4af-40a5-af20-8c34896149be"), signer: authority)
    let liveMove = AccountRelayMoveCommit(account: binding.anchor, directoryReceiptDigest: previous,
        fenceDigest: previous, inboxGeneration: scope.generation, location: successor, manifestDigest: previous, membershipHead: previous,
        membershipSequence: 1, preparedDigest: previous, previous: predecessor, requestId: previous,
        snapshotDigest: previous, ticketDigest: previous)
    let signedLiveMove = try SignedAccountEnrollment(liveMove, signer: authority)
    let continued = try scope.followingLiveMove(signedLiveMove, selectedLocation: successor, binding: binding)
    #expect(continued.generation == scope.generation)
    #expect(continued.relayOrigin == "https://another.example")
    #expect(try continued.verify(entry, target: target, approvedIssuer: approvedIssuer) == ciphertext)
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try scope.followingLiveMove(signedLiveMove, selectedLocation: location, binding: binding)
    }
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try continued.followingLiveMove(signedLiveMove, selectedLocation: successor, binding: binding)
    }
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try scope.followingLiveMove(SignedAccountEnrollment(liveMove, signer: founder), selectedLocation: successor, binding: binding)
    }
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try priorScope.verify(entry, target: target, approvedIssuer: approvedIssuer)
    }
    #expect(throws: AccountEnrollmentError.invalidSignature) {
        try scope.verify(entry, target: CloudflareRelayEndpointKey(), approvedIssuer: approvedIssuer)
    }
    #expect(throws: AccountEnrollmentError.invalidArtifact) {
        try scope.prepareSubmission(Data(count: 8128), operationID: operation, target: target.endpointID, expiresAt: expiry, issuer: issuer)
    }
}
