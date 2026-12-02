import Foundation

struct AccountRelayMoveActivation: AccountEnrollmentStatement, Equatable {
    static let signingPurpose = "relay-move-activation"
    let account: String
    let challenge: String
    let commitDigest: String
    let destinationAccountId: String
    let destinationOrigin: String
    let directoryReceiptDigest: String
    let expiresAt: Int64
    let inboxGeneration: String?
    let locationDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let snapshotDigest: String

    struct Receipt: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-activated"
        let account: String
        let activatedAt: Int64
        let activationDigest: String
        let commitDigest: String
        let destinationAccountId: String
        let destinationOrigin: String
        let directoryReceiptDigest: String
        let inboxGeneration: String?
        let locationDigest: String
        let locationSequence: Int64
        let membershipHead: String
        let membershipSequence: Int64
        let snapshotDigest: String
    }

    static func verify(
        _ activation: SignedAccountEnrollment, receipt: SignedAccountEnrollment, commit: SignedAccountEnrollment,
        destination: CloudflareRelayClient.MoveSigningIdentity, binding: EnrollmentAccountBinding, pinnedAnchor: String
    ) throws -> EnrollmentRelayLocation {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let ordered = try commit.verify(AccountRelayMoveCommit.self, signer: authority)
        let location = try ordered.location.verify(EnrollmentRelayLocation.self, signer: authority)
        let consent = try activation.verify(Self.self, signer: authority)
        let acknowledgement = try receipt.verify(Receipt.self, signer: destination.signingKey)
        let commitDigest = try commit.digest(AccountRelayMoveCommit.self)
        let locationDigest = try ordered.location.digest(EnrollmentRelayLocation.self)
        guard [ordered.account, location.account, consent.account, acknowledgement.account].allSatisfy({ $0 == pinnedAnchor }),
              [location.relayOrigin, consent.destinationOrigin, acknowledgement.destinationOrigin].allSatisfy({ $0 == destination.origin }),
              EnrollmentRelayLocation.accepts(origin: destination.origin, accountID: location.relayAccountId),
              location.sequence > 0, location.previous == ordered.previous,
              consent.destinationAccountId == location.relayAccountId, acknowledgement.destinationAccountId == location.relayAccountId,
              consent.commitDigest == commitDigest, acknowledgement.commitDigest == commitDigest,
              consent.locationDigest == locationDigest, acknowledgement.locationDigest == locationDigest,
              acknowledgement.locationSequence == location.sequence, acknowledgement.activatedAt > 0,
              acknowledgement.activatedAt < consent.expiresAt,
              try acknowledgement.activationDigest == activation.digest(Self.self),
              consent.membershipHead == ordered.membershipHead, acknowledgement.membershipHead == ordered.membershipHead,
              consent.membershipSequence == ordered.membershipSequence, acknowledgement.membershipSequence == ordered.membershipSequence,
              consent.directoryReceiptDigest == ordered.directoryReceiptDigest,
              acknowledgement.directoryReceiptDigest == ordered.directoryReceiptDigest,
              consent.inboxGeneration == ordered.inboxGeneration, acknowledgement.inboxGeneration == ordered.inboxGeneration,
              consent.snapshotDigest == ordered.snapshotDigest, acknowledgement.snapshotDigest == ordered.snapshotDigest,
              [ordered.directoryReceiptDigest, ordered.snapshotDigest].allSatisfy(CloudflareRelayFrame.isDigest) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return location
    }
}

extension CloudflareRelayClient {
    /// Signed evidence for a manually supplied recovery destination.
    public struct RecoveryContinuation: Codable, Equatable, Sendable {
        public let commit: SignedAccountEnrollment
        public let activation: SignedAccountEnrollment
        public let activationReceipt: SignedAccountEnrollment

        public struct Verified: Sendable {
            public let location: EnrollmentRelayLocation
            public let signedLocation: SignedAccountEnrollment
            public let inbox: RelayRecoveryInboxGeneration
            public let evidence: RecoveryContinuation
        }

        /// Verify against the endpoint's last trusted location and membership checkpoint.
        /// The destination identity must be independently obtained from its exact HTTPS origin or already pinned.
        public func verify(following previous: SignedAccountEnrollment, destination: MoveSigningIdentity,
                           binding: EnrollmentAccountBinding, pinnedAnchor: String,
                           knownMembership: EnrollmentMembershipCheckpoint) throws -> Verified {
            let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
            let ordered = try commit.verify(AccountRelayRecoveryCommit.self, signer: authority)
            let location = try ordered.location.verify(EnrollmentRelayLocation.self, signer: authority)
            let inbox = try RelayRecoveryInboxGeneration(commit: commit, selectedLocation: ordered.location, binding: binding,
                pinnedAnchor: pinnedAnchor)
            try ordered.validatePredecessor(previous, successor: location, authority: authority, knownMembership: knownMembership)
            try AccountRelayRecoveryActivation.verify(activation, receipt: activationReceipt, ordered: ordered,
                commitDigest: commit.digest(AccountRelayRecoveryCommit.self), location: location,
                destination: destination, authority: authority)
            return Verified(location: location, signedLocation: ordered.location, inbox: inbox, evidence: self)
        }
    }

    /// Retrieve activated recovery evidence after passkey sign-in at a manually selected destination.
    /// A verified response provides continuity only. Endpoint admission still uses the normal account proof.
    public func readRecoveryContinuation(
        signedIn session: Session, following previous: SignedAccountEnrollment, destination: MoveSigningIdentity,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, knownMembership: EnrollmentMembershipCheckpoint
    ) async throws -> RecoveryContinuation.Verified {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let source = try previous.verify(EnrollmentRelayLocation.self, signer: authority)
        guard source.account == pinnedAnchor, destination.origin == relay.canonicalOrigin else { throw RemoteError.wrongPeer }
        let predecessor = try previous.digest(EnrollmentRelayLocation.self)
        let evidence: RecoveryContinuation = try await movePost("move-stage/recovery-continuation", session: session,
            input: ["previous": predecessor])
        let verified = try evidence.verify(following: previous, destination: destination, binding: binding,
            pinnedAnchor: pinnedAnchor, knownMembership: knownMembership)
        guard verified.location.relayAccountId == session.accountId.uuidString.lowercased() else { throw RemoteError.wrongPeer }
        return verified
    }

    public struct RecoveryForwardingEvidence: Codable, Equatable, Sendable {
        public let ticket: SignedAccountEnrollment
        public let sourceLocation: SignedAccountEnrollment
        public let stop: SignedAccountEnrollment
        public let fence: SignedAccountEnrollment
        public let commit: SignedAccountEnrollment
        public let activation: SignedAccountEnrollment
        public let activationReceipt: SignedAccountEnrollment

        public init(transfer: AccountRelayRecoveryTransfer, sourceLocation: SignedAccountEnrollment,
                    commit: SignedAccountEnrollment, activation: MoveActivationStatus) {
            ticket = transfer.ticket
            self.sourceLocation = sourceLocation
            stop = transfer.stop
            fence = transfer.fence
            self.commit = commit
            self.activation = activation.activation
            activationReceipt = activation.activationReceipt
        }

        public func verify(following previous: SignedAccountEnrollment, destination: MoveSigningIdentity,
                           binding: EnrollmentAccountBinding, pinnedAnchor: String,
                           knownMembership: EnrollmentMembershipCheckpoint) throws -> RecoveryContinuation.Verified {
            guard sourceLocation == previous else { throw AccountEnrollmentError.invalidCheckpoint }
            let verified = try RecoveryContinuation(commit: commit, activation: activation, activationReceipt: activationReceipt)
                .verify(following: previous, destination: destination, binding: binding, pinnedAnchor: pinnedAnchor,
                    knownMembership: knownMembership)
            let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
            let source = try sourceLocation.verify(EnrollmentRelayLocation.self, signer: authority)
            let cut = try stop.verify(RelayWriteLeaseStop.self, signer: authority)
            let frozen = try fence.verify(AccountRelayRecoveryWriteFence.self, signer: authority)
            let ordered = try commit.verify(AccountRelayRecoveryCommit.self, signer: authority)
            let offer = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
            guard offer.account == pinnedAnchor, offer.sourceOrigin == source.relayOrigin,
                  offer.destinationOrigin == destination.origin, offer.destinationAccountId == verified.location.relayAccountId,
                  offer.signingKey == destination.signingKey, offer.requestId == ordered.requestId, offer.previous == ordered.previous,
                  try ticket.digest(AccountRelayMoveTicket.self) == ordered.ticketDigest,
                  cut.account == pinnedAnchor, cut.locationDigest == ordered.previous, cut.locationSequence == source.sequence,
                  cut.relayOrigin == source.relayOrigin, cut.relayAccountId == source.relayAccountId,
                  frozen.account == pinnedAnchor, frozen.locationDigest == cut.locationDigest, frozen.locationSequence == cut.locationSequence,
                  frozen.relayOrigin == cut.relayOrigin, frozen.relayAccountId == cut.relayAccountId,
                  frozen.deadline == cut.deadline, frozen.requestId == cut.requestId, frozen.ticketDigest == ordered.ticketDigest,
                  try stop.digest(RelayWriteLeaseStop.self) == frozen.stopDigest,
                  try fence.digest(AccountRelayRecoveryWriteFence.self) == ordered.fenceDigest,
                  (0...9_007_199_254_740_991).contains(cut.deadline), (1...9_007_199_254_740_991).contains(cut.stoppedAt),
                  frozen.fencedAt > max(cut.stoppedAt, cut.deadline) + 60_000, frozen.fencedAt < offer.expiresAt,
                  [cut.requestId, cut.ticketDigest].allSatisfy(CloudflareRelayFrame.isDigest) else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            return verified
        }
    }

    public struct RecoveryForwarding: Decodable, Sendable {
        public let expiresAt: Int64
        public let evidence: RecoveryForwardingEvidence

        public init(from decoder: any Decoder) throws {
            enum Field: String, CodingKey { case expiresAt }
            expiresAt = try decoder.container(keyedBy: Field.self).decode(Int64.self, forKey: .expiresAt)
            evidence = try RecoveryForwardingEvidence(from: decoder)
        }
    }

    public func publishRecoveryForwarding(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, evidence: RecoveryForwardingEvidence,
        destination: MoveSigningIdentity, binding: EnrollmentAccountBinding, knownMembership: EnrollmentMembershipCheckpoint
    ) async throws -> RecoveryForwarding {
        struct Request: Encodable {
            let endpointId: String
            let evidence: RecoveryForwardingEvidence
            func encode(to encoder: any Encoder) throws {
                enum Field: String, CodingKey { case endpointId }
                var fields = encoder.container(keyedBy: Field.self)
                try fields.encode(endpointId, forKey: .endpointId)
                try evidence.encode(to: encoder)
            }
        }
        try verifyForwardingSource(evidence.sourceLocation, account: account, binding: binding)
        _ = try evidence.verify(following: evidence.sourceLocation, destination: destination, binding: binding,
            pinnedAnchor: account.anchor, knownMembership: knownMembership)
        let result: RecoveryForwarding = try await act(.moveForwardingWrite, account: account, key: key,
            body: JSONEncoder().encode(Request(endpointId: key.endpointID, evidence: evidence)))
        guard result.evidence == evidence else { throw RemoteError.invalidResponse }
        return result
    }

    public func readRecoveryForwarding(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, previousLocation: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding
    ) async throws -> RecoveryForwarding {
        try verifyForwardingSource(previousLocation, account: account, binding: binding)
        let result: RecoveryForwarding = try await act(.moveForwardingRead, account: account, key: key,
            body: JSONEncoder().encode(["endpointId": key.endpointID]))
        guard result.evidence.sourceLocation == previousLocation, Double(result.expiresAt) > Date.now.timeIntervalSince1970 * 1_000 else {
            throw RemoteError.invalidResponse
        }
        return result
    }

    public struct MoveForwardingEvidence: Codable, Equatable, Sendable {
        public let ticket: SignedAccountEnrollment
        public let sourceLocation: SignedAccountEnrollment
        public let prepared: SignedAccountEnrollment
        public let commit: SignedAccountEnrollment
        public let activation: SignedAccountEnrollment
        public let activationReceipt: SignedAccountEnrollment

        public init(ticket: SignedAccountEnrollment, sourceLocation: SignedAccountEnrollment,
                    prepared: SignedAccountEnrollment, commit: SignedAccountEnrollment, activation: MoveActivationStatus) {
            self.ticket = ticket
            self.sourceLocation = sourceLocation
            self.prepared = prepared
            self.commit = commit
            self.activation = activation.activation
            self.activationReceipt = activation.activationReceipt
        }

        /// The destination identity must come from its exact HTTPS origin or a previously pinned copy.
        public func verifiedLocation(
            following previous: SignedAccountEnrollment, destination: MoveSigningIdentity,
            binding: EnrollmentAccountBinding, pinnedAnchor: String, knownMembership: EnrollmentMembershipCheckpoint
        ) throws -> EnrollmentRelayLocation {
            guard sourceLocation == previous else { throw AccountEnrollmentError.invalidCheckpoint }
            let location = try AccountRelayMoveCommit.verifiedContinuation(commit, following: previous, binding: binding,
                pinnedAnchor: pinnedAnchor, knownMembership: knownMembership)
            let selected = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
            let ready = try prepared.verify(AccountRelayMovePrepared.self, signer: destination.signingKey)
            let ordered = try commit.read(AccountRelayMoveCommit.self)
            let source = try previous.read(EnrollmentRelayLocation.self)
            guard selected.signingKey == destination.signingKey, selected.sourceOrigin == source.relayOrigin,
                  [selected.account, ready.account].allSatisfy({ $0 == pinnedAnchor }),
                  [selected.previous, ready.previous].allSatisfy({ $0 == ordered.previous }),
                  [selected.destinationOrigin, ready.destinationOrigin, location.relayOrigin].allSatisfy({ $0 == destination.origin }),
                  selected.destinationAccountId == location.relayAccountId, ready.destinationAccountId == location.relayAccountId,
                  selected.requestId == ordered.requestId, ready.requestId == ordered.requestId,
                  try ticket.digest(AccountRelayMoveTicket.self) == ordered.ticketDigest,
                  try prepared.digest(AccountRelayMovePrepared.self) == ordered.preparedDigest,
                  ready.ticketDigest == ordered.ticketDigest, ready.manifestDigest == ordered.manifestDigest,
                  ready.directoryReceiptDigest == ordered.directoryReceiptDigest, ready.snapshotDigest == ordered.snapshotDigest,
                  ready.fenceDigest == ordered.fenceDigest, ready.membershipSequence == ordered.membershipSequence,
                  ready.membershipHead == ordered.membershipHead else { throw AccountEnrollmentError.invalidArtifact }
            return try AccountRelayMoveActivation.verify(activation, receipt: activationReceipt, commit: commit,
                destination: destination, binding: binding, pinnedAnchor: pinnedAnchor)
        }
    }

    public struct MoveForwarding: Decodable, Sendable {
        public let expiresAt: Int64
        public let evidence: MoveForwardingEvidence

        public init(from decoder: any Decoder) throws {
            enum Field: String, CodingKey { case expiresAt }
            expiresAt = try decoder.container(keyedBy: Field.self).decode(Int64.self, forKey: .expiresAt)
            evidence = try MoveForwardingEvidence(from: decoder)
        }
    }

    /// Submit the durable activation evidence to the source under an admitted endpoint proof.
    public func publishMoveForwarding(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, evidence: MoveForwardingEvidence,
        destination: MoveSigningIdentity, binding: EnrollmentAccountBinding, knownMembership: EnrollmentMembershipCheckpoint
    ) async throws -> MoveForwarding {
        struct Request: Encodable {
            let endpointId: String
            let evidence: MoveForwardingEvidence
            func encode(to encoder: any Encoder) throws {
                enum Field: String, CodingKey { case endpointId }
                var fields = encoder.container(keyedBy: Field.self)
                try fields.encode(endpointId, forKey: .endpointId)
                try evidence.encode(to: encoder)
            }
        }
        try verifyForwardingSource(evidence.sourceLocation, account: account, binding: binding)
        _ = try evidence.verifiedLocation(following: evidence.sourceLocation, destination: destination, binding: binding,
                                          pinnedAnchor: account.anchor, knownMembership: knownMembership)
        let request = Request(endpointId: key.endpointID, evidence: evidence)
        let result: MoveForwarding = try await act(.moveForwardingWrite, account: account, key: key,
                                                   body: JSONEncoder().encode(request))
        guard result.evidence == evidence else { throw RemoteError.invalidResponse }
        return result
    }

    /// Returns signed discovery evidence from the source. Verify the continuation and destination key before connecting.
    public func readMoveForwarding(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, previousLocation: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding, knownMembership: EnrollmentMembershipCheckpoint
    ) async throws -> MoveForwarding {
        try verifyForwardingSource(previousLocation, account: account, binding: binding)
        let result: MoveForwarding = try await act(.moveForwardingRead, account: account, key: key,
                                                   body: JSONEncoder().encode(["endpointId": key.endpointID]))
        guard result.evidence.sourceLocation == previousLocation, Double(result.expiresAt) > Date.now.timeIntervalSince1970 * 1_000 else {
            throw RemoteError.invalidResponse
        }
        _ = try AccountRelayMoveCommit.verifiedContinuation(result.evidence.commit, following: previousLocation,
            binding: binding, pinnedAnchor: account.anchor, knownMembership: knownMembership)
        return result
    }

    private func verifyForwardingSource(_ signed: SignedAccountEnrollment, account: CloudflareRelayAccount,
                                        binding: EnrollmentAccountBinding) throws {
        let authority = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        let location = try signed.verify(EnrollmentRelayLocation.self, signer: authority)
        guard location.account == account.anchor, location.relayOrigin == relay.canonicalOrigin,
              location.relayAccountId == account.id.uuidString.lowercased() else { throw RemoteError.wrongPeer }
    }
}
