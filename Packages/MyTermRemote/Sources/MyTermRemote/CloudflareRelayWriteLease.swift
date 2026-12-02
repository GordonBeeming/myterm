import CryptoKit
import Foundation

struct RelayWriteLeaseRequired: Error {}

struct RelayWriteLeaseLocation: Codable, Equatable, Sendable {
    static let maximumWireInteger: Int64 = 9_007_199_254_740_991
    static let offerLifetime: Int64 = 60_000
    static let leaseLifetime: Int64 = 600_000
    static let protocolVersion = 1

    let account: String
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String

    init(account: String, locationDigest: String, locationSequence: Int64, relayAccountId: String, relayOrigin: String) {
        self.account = account
        self.locationDigest = locationDigest
        self.locationSequence = locationSequence
        self.relayAccountId = relayAccountId
        self.relayOrigin = relayOrigin
    }

    init(_ signed: SignedAccountEnrollment, authority: EnrollmentSigningIdentity, account: CloudflareRelayAccount,
         relay: RelayEndpoint, pinnedWorker: CloudflareRelayClient.MoveSigningIdentity) throws {
        let location = try signed.verify(EnrollmentRelayLocation.self, signer: authority)
        guard location.account == account.anchor, location.relayOrigin == relay.canonicalOrigin,
              location.relayOrigin == pinnedWorker.origin,
              location.relayAccountId == account.id.uuidString.lowercased(),
              EnrollmentRelayLocation.accepts(origin: location.relayOrigin, accountID: location.relayAccountId),
              (0...Self.maximumWireInteger).contains(location.sequence),
              CloudflareRelayFrame.isDigest(location.previous) else { throw RemoteError.wrongPeer }
        self.init(account: location.account, locationDigest: try signed.digest(EnrollmentRelayLocation.self),
                  locationSequence: location.sequence, relayAccountId: location.relayAccountId, relayOrigin: location.relayOrigin)
    }

    func verifyOffer(_ proof: SignedAccountEnrollment, signer: EnrollmentSigningIdentity,
                     now: Int64) throws -> RelayWriteLeaseOffer {
        let offer = try proof.verify(RelayWriteLeaseOffer.self, signer: signer)
        guard offer.location == self, Self.validChallenge(offer.challenge),
              (1...Self.maximumWireInteger - Self.leaseLifetime).contains(offer.issuedAt),
              offer.expiresAt == offer.issuedAt + Self.offerLifetime,
              offer.leaseExpiresAt == offer.issuedAt + Self.leaseLifetime,
              now < offer.expiresAt else { throw RemoteError.invalidResponse }
        return offer
    }

    func verifyAdoptionRequest(_ proof: SignedAccountEnrollment, signer: EnrollmentSigningIdentity) throws -> RelayWriteLeaseAdoptionRequest {
        let request = try proof.verify(RelayWriteLeaseAdoptionRequest.self, signer: signer)
        guard request.location == self, Self.validChallenge(request.challenge), request.leaseProtocol == Self.protocolVersion,
              (Self.offerLifetime...Self.maximumWireInteger).contains(request.expiresAt) else { throw RemoteError.invalidResponse }
        return request
    }

    func verifyAdoptionRefresh(_ proof: SignedAccountEnrollment, signer: EnrollmentSigningIdentity,
                               original: RelayWriteLeaseAdoptionRequest) throws -> RelayWriteLeaseAdoptionRequest {
        let refresh = try verifyAdoptionRequest(proof, signer: signer)
        guard refresh.challenge == original.challenge, refresh.expiresAt > original.expiresAt else {
            throw RemoteError.invalidResponse
        }
        return refresh
    }

    func verifyAdoption(_ proof: SignedAccountEnrollment, signer: EnrollmentSigningIdentity,
                        request: RelayWriteLeaseAdoptionRequest, refresh: RelayWriteLeaseAdoptionRequest? = nil) throws {
        let receipt = try proof.verify(RelayWriteLeaseAdoption.self, signer: signer)
        let expiresAt = refresh?.expiresAt ?? request.expiresAt
        guard receipt.location == self, receipt.challenge == request.challenge, receipt.leaseProtocol == request.leaseProtocol,
              receipt.adoptedAt >= request.expiresAt - Self.offerLifetime, receipt.adoptedAt < expiresAt else {
            throw RemoteError.invalidResponse
        }
    }

    func verifyLease(_ proof: SignedAccountEnrollment, signer: EnrollmentSigningIdentity) throws -> RelayWriteLeaseGrant {
        let grant = try proof.verify(RelayWriteLeaseGrant.self, signer: signer)
        guard grant.location == self, CloudflareRelayFrame.isDigest(grant.offerDigest),
              (1...Self.maximumWireInteger).contains(grant.renewal),
              (1...Self.maximumWireInteger).contains(grant.expiresAt) else { throw RemoteError.invalidResponse }
        return grant
    }

    private static func validChallenge(_ challenge: String) -> Bool {
        guard challenge.utf8.count == 43, let raw = Data(base64URL: challenge) else { return false }
        return raw.count == 32 && raw.base64URL == challenge
    }
}

// Account statements flatten the location fields before signing.
struct RelayWriteLeaseOffer: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-lease-offer"
    let account: String
    let challenge: String
    let expiresAt: Int64
    let issuedAt: Int64
    let leaseExpiresAt: Int64
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String

    var location: RelayWriteLeaseLocation {
        .init(account: account, locationDigest: locationDigest, locationSequence: locationSequence,
              relayAccountId: relayAccountId, relayOrigin: relayOrigin)
    }
}

struct RelayWriteLeaseAdoptionRequest: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-lease-adoption-request"
    let account: String
    let challenge: String
    let expiresAt: Int64
    let leaseProtocol: Int
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String

    var location: RelayWriteLeaseLocation {
        .init(account: account, locationDigest: locationDigest, locationSequence: locationSequence,
              relayAccountId: relayAccountId, relayOrigin: relayOrigin)
    }
}

struct RelayWriteLeaseAdoption: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-lease-adoption"
    let account: String
    let adoptedAt: Int64
    let challenge: String
    let leaseProtocol: Int
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String

    var location: RelayWriteLeaseLocation {
        .init(account: account, locationDigest: locationDigest, locationSequence: locationSequence,
              relayAccountId: relayAccountId, relayOrigin: relayOrigin)
    }
}

struct RelayWriteLeaseGrant: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-lease"
    let account: String
    let expiresAt: Int64
    let locationDigest: String
    let locationSequence: Int64
    let offerDigest: String
    let relayAccountId: String
    let relayOrigin: String
    let renewal: Int64

    var location: RelayWriteLeaseLocation {
        .init(account: account, locationDigest: locationDigest, locationSequence: locationSequence,
              relayAccountId: relayAccountId, relayOrigin: relayOrigin)
    }
}

struct RelayWriteLeaseWorkerOffer: Decodable, Sendable {
    let offer: SignedAccountEnrollment
    let signingKey: EnrollmentSigningIdentity
    let renewal: Int64
    let expiresAt: Int64?
}

struct RelayWriteLeaseInstallation: Decodable, Sendable {
    let expiresAt: Int64
    let renewal: Int64

    func verify(grant: RelayWriteLeaseGrant) throws -> Int64 {
        guard renewal == grant.renewal, expiresAt == grant.expiresAt else { throw RemoteError.invalidResponse }
        return expiresAt
    }
}

extension CloudflareRelayClient {
    /// Obtains the deployment identity through an approved endpoint's signed relay session.
    public func writeLeaseAdoptionOptions(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey) async throws -> MoveSigningIdentity {
        let body = try JSONEncoder().encode(["endpointId": key.endpointID])
        let identity: MoveSigningIdentity = try await act(.writeLeaseAdoptionOptions, account: account, key: key, body: body)
        guard identity.origin == relay.canonicalOrigin else { throw RemoteError.wrongPeer }
        return identity
    }

    func adoptWriteLease(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, genesis: SignedAccountEnrollment,
                         location: SignedAccountEnrollment, request: SignedAccountEnrollment,
                         pinnedWorker: EnrollmentSigningIdentity) async throws -> SignedAccountEnrollment {
        struct Body: Encodable {
            let endpointId: String
            let genesis: SignedAccountEnrollment
            let location: SignedAccountEnrollment
            let proof: SignedAccountEnrollment
        }
        struct Reply: Decodable {
            let adoption: SignedAccountEnrollment
            let signingKey: EnrollmentSigningIdentity
        }
        let body = Body(endpointId: key.endpointID, genesis: genesis, location: location, proof: request)
        let reply: Reply = try await act(.writeLeaseAdopt, account: account, key: key, body: JSONEncoder().encode(body))
        guard reply.signingKey == pinnedWorker else { throw RemoteError.wrongPeer }
        return reply.adoption
    }

    func offerWriteLease(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey) async throws -> RelayWriteLeaseWorkerOffer {
        let body = try JSONEncoder().encode(["endpointId": key.endpointID])
        return try await act(.writeLeaseOffer, account: account, key: key, body: body)
    }

    func installWriteLease(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                           proof: SignedAccountEnrollment) async throws -> RelayWriteLeaseInstallation {
        struct Body: Encodable {
            let endpointId: String
            let proof: SignedAccountEnrollment
        }
        let body = try JSONEncoder().encode(Body(endpointId: key.endpointID, proof: proof))
        return try await act(.writeLeaseInstall, account: account, key: key, body: body)
    }
}

#if os(macOS)
/// An indication from the local authority about the recovery wait.
public enum RelayWriteLeaseRecoveryWait: Equatable, Sendable, Decodable {
    case waiting(remainingMilliseconds: Int64)
    case minimumElapsed
    case clockUnavailable

    public init(from decoder: any Decoder) throws {
        enum Field: String, CodingKey { case state, remainingMs }
        enum State: String, Decodable {
            case waiting
            case minimumElapsed = "minimum-elapsed"
            case clockUnavailable = "clock-unavailable"
        }
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(State.self, forKey: .state) {
        case .waiting:
            let remaining = try fields.decode(Int64.self, forKey: .remainingMs)
            guard (1...RelayWriteLeaseLocation.maximumWireInteger).contains(remaining) else {
                throw RemoteError.invalidResponse
            }
            self = .waiting(remainingMilliseconds: remaining)
        case .minimumElapsed: self = .minimumElapsed
        case .clockUnavailable: self = .clockUnavailable
        }
    }
}
#endif

struct RelayWriteLeaseStop: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-lease-stop"
    let account: String
    let deadline: Int64
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String
    let requestId: String
    let stoppedAt: Int64
    let ticketDigest: String

    static func verify(_ signed: SignedAccountEnrollment, location: RelayWriteLeaseLocation,
                       signer: EnrollmentSigningIdentity) throws -> Self {
        let receipt = try signed.verify(Self.self, signer: signer)
        guard receipt.account == location.account, receipt.locationDigest == location.locationDigest,
              receipt.locationSequence == location.locationSequence, receipt.relayAccountId == location.relayAccountId,
              receipt.relayOrigin == location.relayOrigin,
              (0...RelayWriteLeaseLocation.maximumWireInteger).contains(receipt.deadline),
              (1...RelayWriteLeaseLocation.maximumWireInteger).contains(receipt.stoppedAt),
              CloudflareRelayFrame.isDigest(receipt.requestId), CloudflareRelayFrame.isDigest(receipt.ticketDigest) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    func verifyOriginalTicket(_ signed: SignedAccountEnrollment,
                              destination: CloudflareRelayClient.MoveSigningIdentity,
                              accountID: UUID) throws -> AccountRelayMoveTicket {
        let original = try signed.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        guard try signed.digest(AccountRelayMoveTicket.self) == ticketDigest,
              original.account == account, original.previous == locationDigest, original.sourceOrigin == relayOrigin,
              original.requestId == requestId, original.destinationAccountId == accountID.uuidString.lowercased(),
              original.destinationOrigin == destination.origin, original.signingKey == destination.signingKey,
              stoppedAt < original.expiresAt else { throw AccountEnrollmentError.invalidArtifact }
        return original
    }
}

#if os(macOS)
/// Native inputs for preparing a recovery manifest.
public struct NativeRecoveryMoveSections: Decodable, Sendable {
    public let membershipCheckpoint: EnrollmentMembershipCheckpoint
    public let sections: LocalEnrollmentAuthorityClient.NativeMoveSections
    public let ticketDigest: String
}

public struct PreparedRelayRecoveryManifest: Sendable {
    public let manifest: AccountRelayRecoveryManifest
    public let sections: [AccountRelayMoveSealer.Section: Data]
}

/// On-demand coordination for one selected relay location and one approved endpoint.
/// Keep this instance with the authenticated writer so concurrent writes share a renewal.
public actor CloudflareRelayWriteLeaseClient {
    private let relay: CloudflareRelayClient
    private let account: CloudflareRelayAccount
    private let endpoint: CloudflareRelayEndpointKey
    private let authority: LocalEnrollmentAuthorityClient
    private let binding: EnrollmentAccountBinding
    private let pinnedWorker: CloudflareRelayClient.MoveSigningIdentity
    private var pendingRenewal: Task<Int64?, Error>?
    // An advisory cache for scheduling. The Worker checks its own lease on every mutation.
    private var installedLease: (expiresAt: Int64, refreshAt: ContinuousClock.Instant)?

    public init(relay: CloudflareRelayClient, account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                authority: LocalEnrollmentAuthorityClient, binding: EnrollmentAccountBinding,
                pinnedWorker: CloudflareRelayClient.MoveSigningIdentity) {
        self.relay = relay
        self.account = account
        self.endpoint = key
        self.authority = authority
        self.binding = binding
        self.pinnedWorker = pinnedWorker
    }

    /// Call after the user explicitly requests unavailable-source recovery for this destination.
    /// Retain the signed stop for status and cancellation.
    public func stopForRecovery(
        ticket: SignedAccountEnrollment, destination: CloudflareRelayClient.MoveSigningIdentity,
        destinationAccountID: UUID, requiredFeatures: [String]
    ) async throws -> SignedAccountEnrollment {
        let selection = try await selectedLocation()
        let source = selection.location
        let offer = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let target = destinationAccountID.uuidString.lowercased()
        guard offer.account == source.account, offer.previous == source.locationDigest,
              offer.sourceOrigin == source.relayOrigin, offer.destinationOrigin == destination.origin,
              offer.destinationAccountId == target, offer.signingKey == destination.signingKey,
              offer.requiredFeatures == requiredFeatures, CloudflareRelayFrame.isDigest(offer.requestId),
              destination.origin != source.relayOrigin || target != source.relayAccountId else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let digest = try ticket.digest(AccountRelayMoveTicket.self)
        let request = StopRequest(account: source.account, actor: selection.actor, locationDigest: source.locationDigest,
            locationSequence: source.locationSequence, relayAccountId: source.relayAccountId, relayOrigin: source.relayOrigin,
            requestId: offer.requestId, ticketDigest: digest)
        let pin = LocalEnrollmentAuthorityClient.MoveDestination(origin: destination.origin, relayAccountId: target,
            signingKey: destination.signingKey, requestId: offer.requestId, requiredFeatures: requiredFeatures)
        installedLease = nil
        let signed: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "stop-relay-write-lease", request: sign(request), ticket: ticket, destination: pin)
        )
        let stop = try RelayWriteLeaseStop.verify(signed, location: source, signer: selection.authorityKey)
        guard stop.requestId == offer.requestId, stop.ticketDigest == digest, stop.stoppedAt < offer.expiresAt else {
            throw RemoteError.invalidResponse
        }
        return signed
    }

    /// Reads the wait for this exact active stop. Elapsed minimums are informational.
    public func recoveryWait(for signedStop: SignedAccountEnrollment) async throws -> RelayWriteLeaseRecoveryWait {
        let selection = try await selectedLocation()
        let stop = try RelayWriteLeaseStop.verify(signedStop, location: selection.location, signer: selection.authorityKey)
        return try await recoveryWait(for: signedStop, stop: stop, selection: selection)
    }

    private func recoveryWait(for signedStop: SignedAccountEnrollment, stop: RelayWriteLeaseStop,
                              selection: Selection) async throws -> RelayWriteLeaseRecoveryWait {
        let current = try await status(for: selection, allowStopped: true)
        guard current.stop == signedStop, current.highestExpiresAt == stop.deadline, let wait = current.wait else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        return wait
    }

    /// Validates a current destination ticket for this active stop and returns its digest.
    public func verifyRecoveryTicket(_ ticket: SignedAccountEnrollment,
                                     for signedStop: SignedAccountEnrollment) async throws -> String {
        let (request, digest) = try await recoveryTicketRequest(ticket, for: signedStop)
        let verified: String = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "verify-relay-write-lease-recovery-ticket", request: request, ticket: ticket)
        )
        guard verified == digest else { throw RemoteError.invalidResponse }
        return verified
    }

    /// Requests the authority's durable write fence for the exact stop and current destination ticket.
    public func issueRecoveryWriteFence(stop signedStop: SignedAccountEnrollment,
                                        ticket: SignedAccountEnrollment) async throws -> SignedAccountEnrollment {
        let selection = try await selectedLocation()
        let stop = try RelayWriteLeaseStop.verify(signedStop, location: selection.location, signer: selection.authorityKey)
        let stopDigest = try signedStop.digest(RelayWriteLeaseStop.self)
        let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
        let request = RecoveryFenceRequest(account: stop.account, actor: selection.actor, stopDigest: stopDigest,
            ticketDigest: ticketDigest)
        let signed: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "issue-recovery-write-fence", request: sign(request), ticket: ticket))
        let fence = try signed.verify(AccountRelayRecoveryWriteFence.self, signer: selection.authorityKey)
        guard fence.account == stop.account, fence.deadline == stop.deadline,
              fence.locationDigest == stop.locationDigest, fence.locationSequence == stop.locationSequence,
              fence.relayAccountId == stop.relayAccountId, fence.relayOrigin == stop.relayOrigin,
              fence.requestId == stop.requestId, fence.stopDigest == stopDigest, fence.ticketDigest == ticketDigest,
              (1...RelayWriteLeaseLocation.maximumWireInteger).contains(fence.fencedAt),
              fence.fencedAt > max(stop.deadline, stop.stoppedAt) + 60_000 else {
            throw RemoteError.invalidResponse
        }
        return signed
    }

    private struct RecoveryFenceRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-fence-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let stopDigest: String
        let ticketDigest: String
    }

    /// Captures native manifest inputs and their membership checkpoint in one authority transaction.
    public func exportNativeRecoverySections(ticket: SignedAccountEnrollment,
                                             for signedStop: SignedAccountEnrollment) async throws -> NativeRecoveryMoveSections {
        let (request, digest) = try await recoveryTicketRequest(ticket, for: signedStop)
        let snapshot: NativeRecoveryMoveSections = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "export-native-recovery-sections", request: request, ticket: ticket)
        )
        let checkpoint = snapshot.membershipCheckpoint
        guard snapshot.ticketDigest == digest, CloudflareRelayFrame.isDigest(checkpoint.digest),
              (0...RelayWriteLeaseLocation.maximumWireInteger).contains(checkpoint.sequence),
              (checkpoint.sequence == 0) == (checkpoint.digest == account.anchor) else {
            throw RemoteError.invalidResponse
        }
        return snapshot
    }

    /// Prepares the consent manifest from the authority's current native snapshot and
    /// the inner encrypted directory. Any current-state artifact must be verified by its producer.
    public func prepareRecoveryManifest(
        ticket: SignedAccountEnrollment, for signedStop: SignedAccountEnrollment, directory: Data,
        verifiedCurrentState: (bytes: Data, provenanceDigest: String)? = nil
    ) async throws -> PreparedRelayRecoveryManifest {
        guard directory.count <= 6 * 1_024 * 1_024 else { throw AccountEnrollmentError.invalidArtifact }
        let snapshot = try await exportNativeRecoverySections(ticket: ticket, for: signedStop)
        let checkpoint = snapshot.membershipCheckpoint
        let authorityKey = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        let directoryDigest = try AccountDirectory.verifiedMoveReceiptDigest(directory, authority: authorityKey,
            account: account.anchor, membership: checkpoint)
        let native = snapshot.sections
        var sections: [AccountRelayMoveSealer.Section: Data] = [
            .directory: directory, .membership: Data(native.membership.utf8),
            .enrollmentAllocations: Data(native.enrollmentAllocations.utf8),
            .relayConfiguration: Data(native.relayConfiguration.utf8),
        ]
        var provenance: [AccountRelayMoveSealer.Section: String] = [.directory: directoryDigest]
        if let verifiedCurrentState {
            sections[.currentState] = verifiedCurrentState.bytes
            provenance[.currentState] = verifiedCurrentState.provenanceDigest
        }
        let artifacts = try sections.map { section, bytes in
            try AccountRelayRecoveryManifest.Artifact(section: section, bytes: bytes,
                provenanceDigest: provenance[section] ?? checkpoint.digest)
        }
        let manifest = try AccountRelayRecoveryManifest(account: account.anchor, ticketDigest: snapshot.ticketDigest,
            membershipCheckpoint: checkpoint, artifacts: artifacts)
        return PreparedRelayRecoveryManifest(manifest: manifest, sections: sections)
    }

    /// Checks the signed evidence and current native sections. A verified digest is not a move commit.
    public func verifyRecoveryConsent(
        _ consent: SignedAccountEnrollment, manifest: AccountRelayRecoveryManifest,
        fence: SignedAccountEnrollment, ticket: SignedAccountEnrollment
    ) async throws -> String {
        let digest = try manifest.validatedDigest()
        guard manifest.account == account.anchor, try manifest.ticketDigest == ticket.digest(AccountRelayMoveTicket.self) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let verified: String = try await authority.relayWriteLeaseCommand(
            RecoveryConsentCommand(input: .init(consent: consent, fence: fence, manifest: manifest, ticket: ticket))
        )
        guard verified == digest else { throw RemoteError.invalidResponse }
        return verified
    }

    /// Verifies recovery evidence with the authority before encrypting the retained section bytes.
    public func sealRecoveryTransfer(
        _ prepared: PreparedRelayRecoveryManifest, consent: SignedAccountEnrollment,
        fence: SignedAccountEnrollment, stop: SignedAccountEnrollment, ticket: SignedAccountEnrollment
    ) async throws -> AccountRelayRecoveryTransfer {
        let authorityKey = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        _ = try stop.verify(RelayWriteLeaseStop.self, signer: authorityKey)
        let verified = try await verifyRecoveryConsent(consent, manifest: prepared.manifest, fence: fence, ticket: ticket)
        return try AccountRelayRecoveryTransfer.seal(prepared, consent: consent, fence: fence, stop: stop, ticket: ticket,
            verifiedManifestDigest: verified)
    }

    /// Rechecks the destination receipt against the ordering authority's current recovery evidence.
    public func verifyRecoveryPreparation(_ prepared: SignedAccountEnrollment,
                                          transfer: AccountRelayRecoveryTransfer) async throws -> String {
        let expected = try prepared.digest(AccountRelayRecoveryPrepared.self)
        let evidence = RecoveryConsentCommand.Input(consent: transfer.consent, fence: transfer.fence,
            manifest: transfer.manifest, ticket: transfer.ticket)
        let verified: String = try await authority.relayWriteLeaseCommand(
            RecoveryPreparationCommand(input: .init(evidence: evidence, prepared: prepared))
        )
        guard verified == expected else { throw RemoteError.invalidResponse }
        return verified
    }

    private struct RecoveryPreparationCommand: Encodable, Sendable {
        struct Input: Encodable, Sendable {
            let evidence: RecoveryConsentCommand.Input
            let prepared: SignedAccountEnrollment
        }

        let operation = "verify-recovery-preparation"
        let input: Input
    }

    /// Call after the user gives final approval for this exact prepared recovery.
    public func commitRecoveryMove(_ prepared: SignedAccountEnrollment, transfer: AccountRelayRecoveryTransfer,
                                   finalApproval: Bool) async throws -> SignedAccountEnrollment {
        guard finalApproval, transfer.manifest.account == account.anchor else { throw AccountEnrollmentError.invalidArtifact }
        let authorityKey = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        let fence = try transfer.fence.verify(AccountRelayRecoveryWriteFence.self, signer: authorityKey)
        let ticket = try transfer.ticket.read(AccountRelayMoveTicket.self)
        try transfer.verifyPrepared(prepared, ticket: ticket)
        let ready = try prepared.read(AccountRelayRecoveryPrepared.self)
        let preparedDigest = try prepared.digest(AccountRelayRecoveryPrepared.self)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: endpoint.rawRepresentation)
        let actor = EnrollmentSigningIdentity(key.publicKey)
        let consent = try transfer.consent.verify(AccountRelayRecoveryConsent.self, signer: actor)
        let approval = try SignedAccountEnrollment(RecoveryFinalApproval(account: account.anchor, actor: actor,
            consentDigest: ready.consentDigest, preparedDigest: preparedDigest), signer: key)
        let evidence = RecoveryConsentCommand.Input(consent: transfer.consent, fence: transfer.fence,
            manifest: transfer.manifest, ticket: transfer.ticket)
        let receipt: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            RecoveryCommitCommand(input: .init(approval: approval, preparation: .init(evidence: evidence, prepared: prepared)))
        )
        let commit = try receipt.verify(AccountRelayRecoveryCommit.self, signer: authorityKey)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authorityKey)
        guard commit.account == account.anchor, commit.preparedDigest == preparedDigest,
              commit.consentDigest == ready.consentDigest, commit.directoryReceiptDigest == ready.directoryReceiptDigest,
              commit.fenceDigest == ready.fenceDigest, commit.inboxGeneration == ready.inboxGeneration,
              commit.manifestDigest == ready.manifestDigest, commit.membershipHead == consent.membershipHead,
              commit.membershipSequence == consent.membershipSequence, commit.previous == ready.previous,
              commit.requestId == ready.requestId, commit.snapshotDigest == ready.snapshotDigest,
              commit.ticketDigest == ready.ticketDigest, location.account == account.anchor, location.previous == ready.previous,
              fence.locationSequence >= 0, fence.locationSequence < RelayWriteLeaseLocation.maximumWireInteger,
              location.sequence == fence.locationSequence + 1, location.relayOrigin == ticket.destinationOrigin,
              location.relayAccountId == ticket.destinationAccountId else { throw RemoteError.invalidResponse }
        return receipt
    }

    private struct RecoveryFinalApproval: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-recovery-final-approval"
        let account: String
        let actor: EnrollmentSigningIdentity
        let consentDigest: String
        let preparedDigest: String
    }

    private struct RecoveryCommitCommand: Encodable, Sendable {
        struct Input: Encodable, Sendable {
            let approval: SignedAccountEnrollment
            let preparation: RecoveryPreparationCommand.Input
        }

        let operation = "commit-recovery-move"
        let input: Input
    }

    private struct RecoveryConsentCommand: Encodable, Sendable {
        struct Input: Encodable, Sendable {
            let consent: SignedAccountEnrollment
            let fence: SignedAccountEnrollment
            let manifest: AccountRelayRecoveryManifest
            let ticket: SignedAccountEnrollment
        }

        let operation = "verify-recovery-consent"
        let input: Input
    }

    private func recoveryTicketRequest(_ ticket: SignedAccountEnrollment,
                                       for signedStop: SignedAccountEnrollment) async throws -> (SignedAccountEnrollment, String) {
        let selection = try await selectedLocation()
        let stop = try RelayWriteLeaseStop.verify(signedStop, location: selection.location, signer: selection.authorityKey)
        let digest = try ticket.digest(AccountRelayMoveTicket.self)
        let request = RecoveryTicketRequest(account: stop.account, actor: selection.actor,
            stopDigest: try signedStop.digest(RelayWriteLeaseStop.self), ticketDigest: digest)
        return (try sign(request), digest)
    }

    /// Retain the same reservation nonce and expiry if the response is interrupted.
    /// A replacement reservation still requires separate recovery authorization.
    public func renewRecoveryTicket(
        for signedStop: SignedAccountEnrollment, originalTicket: SignedAccountEnrollment,
        destination: CloudflareRelayClient, signedIn session: CloudflareRelayClient.Session,
        requestNonce: Data, expiresAt: Int64
    ) async throws -> SignedAccountEnrollment {
        let selection = try await selectedLocation()
        let stop = try RelayWriteLeaseStop.verify(signedStop, location: selection.location, signer: selection.authorityKey)
        let reserved = try originalTicket.read(AccountRelayMoveTicket.self)
        guard try originalTicket.digest(AccountRelayMoveTicket.self) == stop.ticketDigest,
              reserved.destinationOrigin == destination.relay.canonicalOrigin,
              reserved.destinationAccountId == session.accountId.uuidString.lowercased(),
              session.isBound(to: destination.relay) else { throw RemoteError.wrongPeer }
        guard reserved.expiresAt <= Self.now,
              try await recoveryWait(for: signedStop, stop: stop, selection: selection) == .minimumElapsed else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let identity = try await destination.moveSigningIdentity()
        let original = try stop.verifyOriginalTicket(originalTicket, destination: identity, accountID: session.accountId)
        let ticket = try await destination.reserveMove(signedIn: session, genesis: binding.genesis,
            sourceLocation: selection.signed, requiredFeatures: original.requiredFeatures,
            requestNonce: requestNonce, expiresAt: expiresAt)
        _ = try await verifyRecoveryTicket(ticket, for: signedStop)
        return ticket
    }

    /// Cancels this exact pre-commit stop. Reuse the operation ID after an interrupted response.
    @discardableResult
    public func cancelRecovery(stop signedStop: SignedAccountEnrollment, operationID: UUID) async throws -> SignedAccountEnrollment {
        let selection = try await selectedLocation()
        let stop = try RelayWriteLeaseStop.verify(signedStop, location: selection.location, signer: selection.authorityKey)
        let operation = operationID.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        let stopDigest = try signedStop.digest(RelayWriteLeaseStop.self)
        let request = ResumeRequest(account: stop.account, actor: selection.actor, locationDigest: stop.locationDigest,
            operationId: operation, stopDigest: stopDigest)
        let signed: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "resume-relay-write-lease", request: sign(request))
        )
        let result = try signed.verify(ResumeReceipt.self, signer: selection.authorityKey)
        guard result.account == stop.account, result.locationDigest == stop.locationDigest,
              result.operationId == operation, result.stopDigest == stopDigest, result.resumedAt >= stop.stoppedAt else {
            throw RemoteError.invalidResponse
        }
        return signed
    }

    /// Orders cancellation first, then releases the staged destination. Reuse the operation ID if either response is lost.
    public func cancelStagedRecovery(_ transfer: AccountRelayRecoveryTransfer, operationID: UUID,
                                     destination: CloudflareRelayClient, signedIn session: CloudflareRelayClient.Session) async throws {
        _ = try destination.recoveryCancellationTicket(transfer, session: session)
        let resume = try await cancelRecovery(stop: transfer.stop, operationID: operationID)
        try await destination.abortStagedRecovery(signedIn: session, transfer: transfer, resume: resume)
    }

    /// Performs the explicit online adoption. Reuses the authority's persisted challenge after an interrupted response.
    public func adopt() async throws {
        let selection = try await selectedLocation()
        let status = try await status(for: selection)
        if let receipt = status.adoptionReceipt {
            try verifyAdoption(receipt, request: status.adoptionRequest, refresh: status.adoptionRefresh, selection: selection)
            return
        }

        try await Self.submitAdoption(pending: status.adoptionRequest, latestRefresh: status.adoptionRefresh, begin: {
            try await authority.relayWriteLeaseCommand(
                AuthorityCommand(operation: "begin-relay-write-lease-adoption",
                    request: sign(AdoptionIntent(location: selection.location, actor: selection.actor,
                        operationId: Self.operationID(), leaseProtocol: RelayWriteLeaseLocation.protocolVersion,
                        workerSigningKey: pinnedWorker.signingKey)))
            )
        }, refresh: { original, previous in
            try await refreshAdoption(original: original, previous: previous, selection: selection)
        }, complete: { original, latestRefresh in
            try await completeAdoption(original, refresh: latestRefresh, selection: selection)
        })
    }

    static func submitAdoption(
        pending: SignedAccountEnrollment?, latestRefresh: SignedAccountEnrollment?,
        begin: () async throws -> SignedAccountEnrollment,
        refresh: (SignedAccountEnrollment, SignedAccountEnrollment) async throws -> SignedAccountEnrollment,
        complete: (SignedAccountEnrollment, SignedAccountEnrollment?) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        guard let pending else {
            guard latestRefresh == nil else { throw RemoteError.invalidResponse }
            try await complete(begin(), nil)
            return
        }
        do {
            try await complete(pending, latestRefresh)
        } catch RemoteError.server(status: 409) {
            let previous = latestRefresh ?? pending
            guard try previous.read(RelayWriteLeaseAdoptionRequest.self).expiresAt <= Self.now else {
                throw RemoteError.server(status: 409)
            }
            // The old proof may have committed. Refresh only its deadline and retain its challenge.
            let next = try await refresh(pending, previous)
            try await complete(pending, next)
        }
    }

    /// Called as part of an ordinary authorized write. A legacy location hasn't opted in and returns nil.
    /// The returned deadline is advisory. The relay validates its persisted lease at the mutation.
    @discardableResult
    public func renewIfNeeded() async throws -> Int64? {
        let clock = ContinuousClock()
        let refreshThreshold = RelayWriteLeaseLocation.leaseLifetime / 2
        if let installedLease, clock.now < installedLease.refreshAt,
           installedLease.expiresAt - Self.now >= refreshThreshold {
            return installedLease.expiresAt
        }
        if let pendingRenewal { return try await pendingRenewal.value }
        let task = Task { try await renew() }
        pendingRenewal = task
        defer { pendingRenewal = nil }
        let expiresAt = try await task.value
        installedLease = expiresAt.map { expiresAt in
            let delay = max(0, min(refreshThreshold, expiresAt - Self.now - refreshThreshold))
            return (expiresAt, clock.now.advanced(by: .milliseconds(delay)))
        }
        return expiresAt
    }

    public func writeCurrentState(expectedRevision: Int64, ciphertext: Data) async throws -> Int64 {
        try await renewIfNeeded()
        return try await relay.writeCurrentState(account: account, key: endpoint, expectedRevision: expectedRevision,
                                                 ciphertext: ciphertext)
    }

    public func enqueuePendingOperation(operationID: Data, targetEndpointID: String, expiresAt: Int64,
                                        ciphertext: Data) async throws {
        try await renewIfNeeded()
        try await relay.enqueuePendingOperation(account: account, key: endpoint, operationID: operationID,
            targetEndpointID: targetEndpointID, expiresAt: expiresAt, ciphertext: ciphertext)
    }

    public func enqueueRecoveryPendingOperation(_ submission: RelayRecoveryInboxSubmission,
                                                generation: RelayRecoveryInboxGeneration) async throws {
        try await renewIfNeeded()
        try await relay.enqueueRecoveryPendingOperation(account: account, key: endpoint, generation: generation, submission: submission)
    }

    public func acknowledgePendingOperation(operationID: Data, issuerEndpointID: String,
                                            generation: RelayRecoveryInboxGeneration? = nil) async throws {
        try await Self.acknowledgeWithLease(acknowledge: {
            try await relay.acknowledgePendingOperation(account: account, key: endpoint, operationID: operationID,
                issuerEndpointID: issuerEndpointID, generation: generation, distinguishLeaseRequired: true)
        }, renew: {
            installedLease = nil
            return try await renewIfNeeded()
        })
    }

    static func acknowledgeWithLease(
        acknowledge: () async throws -> Void, renew: () async throws -> Int64?,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        do {
            try await acknowledge()
        } catch is RelayWriteLeaseRequired {
            guard try await renew() != nil else { throw RemoteError.server(status: 409) }
            do {
                try await acknowledge()
            } catch is RelayWriteLeaseRequired {
                throw RemoteError.server(status: 409)
            }
        }
    }

    private func renew() async throws -> Int64? {
        let selection = try await selectedLocation()
        let status = try await status(for: selection)
        guard let adoption = status.adoptionReceipt else {
            // A pending adoption can already have gated the Worker before returning its receipt.
            guard status.adoptionRequest == nil, status.adoptionRefresh == nil, status.lease == nil, status.renewal == 0 else {
                throw AccountEnrollmentError.localAuthorityFailed
            }
            return nil
        }
        try verifyAdoption(adoption, request: status.adoptionRequest, refresh: status.adoptionRefresh, selection: selection)

        let lastGrant = try status.lease.map { try selection.location.verifyLease($0, signer: selection.authorityKey) }
        guard status.renewal == (lastGrant?.renewal ?? 0), status.highestExpiresAt == (lastGrant?.expiresAt ?? 0) else {
            throw RemoteError.invalidResponse
        }
        let reply = try await Self.offerRecoveringWitness(proof: status.lease, grant: lastGrant, offer: {
            try await relay.offerWriteLease(account: account, key: endpoint)
        }, install: { proof in
            try await relay.installWriteLease(account: account, key: endpoint, proof: proof)
        })
        guard reply.signingKey == pinnedWorker.signingKey, (0...status.renewal).contains(reply.renewal) else {
            throw RemoteError.invalidResponse
        }
        let now = Self.now
        let offer = try selection.location.verifyOffer(reply.offer, signer: pinnedWorker.signingKey, now: now)
        let offerDigest = try reply.offer.digest(RelayWriteLeaseOffer.self)

        if let lastGrant, reply.renewal == lastGrant.renewal {
            guard reply.expiresAt == lastGrant.expiresAt else { throw RemoteError.invalidResponse }
            if lastGrant.expiresAt - now >= RelayWriteLeaseLocation.leaseLifetime / 2 { return lastGrant.expiresAt }
        } else if let lastGrant, let proof = status.lease, lastGrant.offerDigest == offerDigest {
            return try await install(proof, grant: lastGrant, offer: offer, offerDigest: offerDigest)
        }

        guard status.renewal < RelayWriteLeaseLocation.maximumWireInteger else { throw RemoteError.invalidResponse }
        let next = status.renewal + 1
        let request = LeaseRequest(account: account.anchor, actor: selection.actor, offerDigest: offerDigest,
                                   operationId: Self.operationID(), renewal: next)
        let proof: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "issue-relay-write-lease", request: sign(request), offer: reply.offer)
        )
        let grant = try selection.location.verifyLease(proof, signer: selection.authorityKey)
        guard grant.renewal == next else { throw RemoteError.invalidResponse }
        return try await install(proof, grant: grant, offer: offer, offerDigest: offerDigest)
    }

    static func offerRecoveringWitness(
        proof: SignedAccountEnrollment?, grant: RelayWriteLeaseGrant?,
        offer: () async throws -> RelayWriteLeaseWorkerOffer,
        install: (SignedAccountEnrollment) async throws -> RelayWriteLeaseInstallation,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> RelayWriteLeaseWorkerOffer {
        do {
            return try await offer()
        } catch RemoteError.server(status: 409) {
            guard let proof, let grant else { throw RemoteError.server(status: 409) }
            // The Worker can republish the witness for this exact grant without extending its deadline.
            let installed = try await install(proof)
            _ = try installed.verify(grant: grant)
            return try await offer()
        }
    }

    private func install(_ proof: SignedAccountEnrollment, grant: RelayWriteLeaseGrant,
                         offer: RelayWriteLeaseOffer, offerDigest: String) async throws -> Int64 {
        guard grant.offerDigest == offerDigest, grant.expiresAt == offer.leaseExpiresAt else {
            throw RemoteError.invalidResponse
        }
        let installed = try await relay.installWriteLease(account: account, key: endpoint, proof: proof)
        return try installed.verify(grant: grant)
    }

    private func completeAdoption(_ request: SignedAccountEnrollment, refresh: SignedAccountEnrollment?,
                                  selection: Selection) async throws {
        let decoded = try selection.location.verifyAdoptionRequest(request, signer: selection.authorityKey)
        let latest = try refresh.map {
            try selection.location.verifyAdoptionRefresh($0, signer: selection.authorityKey, original: decoded)
        }
        let receipt = try await relay.adoptWriteLease(account: account, key: endpoint, genesis: binding.genesis,
            location: selection.signed, request: refresh ?? request, pinnedWorker: pinnedWorker.signingKey)
        try selection.location.verifyAdoption(receipt, signer: pinnedWorker.signingKey, request: decoded, refresh: latest)
        let recorded: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "record-relay-write-lease-adoption", receipt: receipt)
        )
        guard recorded == receipt else { throw RemoteError.invalidResponse }
    }

    private func refreshAdoption(original: SignedAccountEnrollment, previous: SignedAccountEnrollment,
                                 selection: Selection) async throws -> SignedAccountEnrollment {
        let location = selection.location
        let request = try AdoptionRefreshRequest(account: location.account, actor: selection.actor,
            locationDigest: location.locationDigest, locationSequence: location.locationSequence,
            operationId: Self.operationID(), originalRequestDigest: original.digest(RelayWriteLeaseAdoptionRequest.self),
            previousRequestDigest: previous.digest(RelayWriteLeaseAdoptionRequest.self),
            relayAccountId: location.relayAccountId, relayOrigin: location.relayOrigin)
        let proof: SignedAccountEnrollment = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "refresh-relay-write-lease-adoption", request: sign(request))
        )
        let decoded = try location.verifyAdoptionRequest(original, signer: selection.authorityKey)
        let refreshed = try location.verifyAdoptionRefresh(proof, signer: selection.authorityKey, original: decoded)
        guard try refreshed.expiresAt > previous.read(RelayWriteLeaseAdoptionRequest.self).expiresAt else {
            throw RemoteError.invalidResponse
        }
        return proof
    }

    private func verifyAdoption(_ receipt: SignedAccountEnrollment, request: SignedAccountEnrollment?,
                                refresh: SignedAccountEnrollment?, selection: Selection) throws {
        guard let request else { throw RemoteError.invalidResponse }
        let decoded = try selection.location.verifyAdoptionRequest(request, signer: selection.authorityKey)
        let latest = try refresh.map {
            try selection.location.verifyAdoptionRefresh($0, signer: selection.authorityKey, original: decoded)
        }
        try selection.location.verifyAdoption(receipt, signer: pinnedWorker.signingKey, request: decoded, refresh: latest)
    }

    private func status(for selection: Selection, allowStopped: Bool = false) async throws -> AuthorityStatus {
        let status: AuthorityStatus = try await authority.relayWriteLeaseCommand(
            AuthorityCommand(operation: "relay-write-lease-status",
                             request: sign(StatusRequest(location: selection.location, actor: selection.actor)))
        )
        guard allowStopped || status.stop == nil else { throw RemoteError.invalidResponse }
        return status
    }

    private func selectedLocation() async throws -> Selection {
        let authorityKey = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        guard let signed = try await authority.relayLocation(binding: binding, pinnedAnchor: account.anchor) else {
            throw AccountEnrollmentError.wrongAccount
        }
        let location = try RelayWriteLeaseLocation(signed, authority: authorityKey, account: account,
                                                  relay: relay.relay, pinnedWorker: pinnedWorker)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: endpoint.rawRepresentation)
        return Selection(signed: signed, location: location, authorityKey: authorityKey, actor: EnrollmentSigningIdentity(key.publicKey))
    }

    private func sign(_ value: some AccountEnrollmentStatement) throws -> SignedAccountEnrollment {
        try SignedAccountEnrollment(value, signer: Curve25519.Signing.PrivateKey(rawRepresentation: endpoint.rawRepresentation))
    }

    private static var now: Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    private static func operationID() -> String {
        UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    private struct Selection {
        let signed: SignedAccountEnrollment
        let location: RelayWriteLeaseLocation
        let authorityKey: EnrollmentSigningIdentity
        let actor: EnrollmentSigningIdentity
    }

    private struct AuthorityCommand: Encodable, Sendable {
        let operation: String
        var request: SignedAccountEnrollment?
        var receipt: SignedAccountEnrollment?
        var offer: SignedAccountEnrollment?
        var ticket: SignedAccountEnrollment?
        var destination: LocalEnrollmentAuthorityClient.MoveDestination?
    }

    private struct AuthorityStatus: Decodable, Sendable {
        let adoptionRequest: SignedAccountEnrollment?
        let adoptionRefresh: SignedAccountEnrollment?
        let adoptionReceipt: SignedAccountEnrollment?
        let highestExpiresAt: Int64
        let lease: SignedAccountEnrollment?
        let renewal: Int64
        let stop: SignedAccountEnrollment?
        let wait: RelayWriteLeaseRecoveryWait?
    }

    private struct StopRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-stop-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let locationDigest: String
        let locationSequence: Int64
        let relayAccountId: String
        let relayOrigin: String
        let requestId: String
        let ticketDigest: String
    }

    private struct ResumeRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-resume-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let locationDigest: String
        let operationId: String
        let stopDigest: String
    }

    private struct RecoveryTicketRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-recovery-ticket-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let stopDigest: String
        let ticketDigest: String
    }

    private struct ResumeReceipt: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-resume"
        let account: String
        let locationDigest: String
        let operationId: String
        let resumedAt: Int64
        let stopDigest: String
    }

    private struct LeaseRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let offerDigest: String
        let operationId: String
        let renewal: Int64
    }

    private struct StatusRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-status-request"
        let location: RelayWriteLeaseLocation
        let actor: EnrollmentSigningIdentity

        init(location: RelayWriteLeaseLocation, actor: EnrollmentSigningIdentity) {
            self.location = location
            self.actor = actor
        }

        enum CodingKeys: String, CodingKey { case actor }

        init(from decoder: any Decoder) throws {
            location = try RelayWriteLeaseLocation(from: decoder)
            actor = try decoder.container(keyedBy: CodingKeys.self).decode(EnrollmentSigningIdentity.self, forKey: .actor)
        }

        func encode(to encoder: any Encoder) throws {
            try location.encode(to: encoder)
            var body = encoder.container(keyedBy: CodingKeys.self)
            try body.encode(actor, forKey: .actor)
        }
    }

    private struct AdoptionRefreshRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-adoption-refresh-request"
        let account: String
        let actor: EnrollmentSigningIdentity
        let locationDigest: String
        let locationSequence: Int64
        let operationId: String
        let originalRequestDigest: String
        let previousRequestDigest: String
        let relayAccountId: String
        let relayOrigin: String
    }

    private struct AdoptionIntent: AccountEnrollmentStatement {
        static let signingPurpose = "relay-write-lease-adoption-intent"
        let location: RelayWriteLeaseLocation
        let actor: EnrollmentSigningIdentity
        let operationId: String
        let leaseProtocol: Int
        let workerSigningKey: EnrollmentSigningIdentity

        init(location: RelayWriteLeaseLocation, actor: EnrollmentSigningIdentity,
             operationId: String, leaseProtocol: Int, workerSigningKey: EnrollmentSigningIdentity) {
            self.location = location
            self.actor = actor
            self.operationId = operationId
            self.leaseProtocol = leaseProtocol
            self.workerSigningKey = workerSigningKey
        }

        enum CodingKeys: String, CodingKey { case actor, operationId, leaseProtocol, workerSigningKey }

        init(from decoder: any Decoder) throws {
            location = try RelayWriteLeaseLocation(from: decoder)
            let body = try decoder.container(keyedBy: CodingKeys.self)
            actor = try body.decode(EnrollmentSigningIdentity.self, forKey: .actor)
            operationId = try body.decode(String.self, forKey: .operationId)
            leaseProtocol = try body.decode(Int.self, forKey: .leaseProtocol)
            workerSigningKey = try body.decode(EnrollmentSigningIdentity.self, forKey: .workerSigningKey)
        }

        func encode(to encoder: any Encoder) throws {
            try location.encode(to: encoder)
            var body = encoder.container(keyedBy: CodingKeys.self)
            try body.encode(actor, forKey: .actor)
            try body.encode(operationId, forKey: .operationId)
            try body.encode(leaseProtocol, forKey: .leaseProtocol)
            try body.encode(workerSigningKey, forKey: .workerSigningKey)
        }
    }
}
#endif
