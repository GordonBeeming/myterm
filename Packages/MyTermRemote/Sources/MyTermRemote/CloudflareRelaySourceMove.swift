import CryptoKit
import Foundation

extension CloudflareRelayClient {
    public struct SourceMoveContext: Sendable {
        public let sourceAccountID: UUID
        public let sourceOrigin: String
        public let requestID: String
        public let ticketDigest: String
        fileprivate let anchor: String
        fileprivate let predecessor: String
        fileprivate let expiresAt: Int64
        fileprivate let authority: EnrollmentSigningIdentity
        fileprivate let genesis: SignedAccountEnrollment
        fileprivate let location: SignedAccountEnrollment
        fileprivate let ticket: SignedAccountEnrollment

        public init(binding: EnrollmentAccountBinding, pinnedAnchor: String, sourceLocation: SignedAccountEnrollment,
                    ticket: SignedAccountEnrollment, destination: MoveSigningIdentity, destinationAccountID: UUID,
                    requestID: String, requiredFeatures: [String]) throws {
            let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
            let source = try sourceLocation.verify(EnrollmentRelayLocation.self, signer: authority)
            let offer = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
            let predecessor = try sourceLocation.digest(EnrollmentRelayLocation.self)
            let destinationID = destinationAccountID.uuidString.lowercased()
            guard source.account == pinnedAnchor, offer.account == pinnedAnchor,
                  let sourceAccountID = UUID(uuidString: source.relayAccountId),
                  EnrollmentRelayLocation.accepts(origin: source.relayOrigin, accountID: source.relayAccountId),
                  EnrollmentRelayLocation.accepts(origin: destination.origin, accountID: destinationID),
                  source.relayOrigin != destination.origin || source.relayAccountId != destinationID,
                  (0...9_007_199_254_740_991).contains(source.sequence),
                  CloudflareRelayFrame.isDigest(source.previous),
                  (source.sequence == 0) == (source.previous == pinnedAnchor),
                  offer.sourceOrigin == source.relayOrigin, offer.previous == predecessor,
                  offer.destinationAccountId == destinationID, offer.destinationOrigin == destination.origin,
                  offer.signingKey == destination.signingKey, offer.requestId == requestID,
                  CloudflareRelayFrame.isDigest(requestID), offer.requiredFeatures == requiredFeatures,
                  !requiredFeatures.isEmpty, Set(requiredFeatures).sorted() == requiredFeatures,
                  Set(requiredFeatures).isSubset(of: ["opaque-account-state-v1", "pending-operation-inbox-v1"]),
                  (1...9_007_199_254_740_991).contains(offer.expiresAt),
                  offer.transferSuite == "HPKE-P256-HKDF-SHA256-AES-256-GCM",
                  let transferKey = Data(base64URL: offer.transferKey), transferKey.count == 65,
                  transferKey.base64URL == offer.transferKey else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            _ = try P256.KeyAgreement.PublicKey(x963Representation: transferKey)
            self.sourceAccountID = sourceAccountID
            sourceOrigin = source.relayOrigin
            self.requestID = requestID
            ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
            anchor = pinnedAnchor
            self.predecessor = predecessor
            expiresAt = offer.expiresAt
            self.authority = authority
            genesis = binding.genesis
            location = sourceLocation
            self.ticket = ticket
        }
    }

    public struct SourceMoveChallenge: Sendable {
        public let challenge: String
        public let rpId: String
        public let timeout: Int64
        public let expiresAt: Int64
        fileprivate let context: SourceMoveContext

        public func signExportGrant(for context: SourceMoveContext, signedBy issuer: Curve25519.Signing.PrivateKey) throws
            -> SignedAccountEnrollment {
            guard matches(context), sourceMoveNow < min(expiresAt, context.expiresAt) else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            let grant = SourceExportGrant(account: context.anchor, challenge: challenge,
                expiresAt: min(expiresAt, context.expiresAt), issuerEndpointId: try EnrollmentSigningIdentity(issuer.publicKey).id,
                previous: context.predecessor, requestId: context.requestID, sourceAccountId: context.sourceAccountID.uuidString.lowercased(),
                sourceOrigin: context.sourceOrigin, ticketDigest: context.ticketDigest)
            return try SignedAccountEnrollment(grant, signer: issuer)
        }

        fileprivate func matches(_ expected: SourceMoveContext) -> Bool {
            context.sourceAccountID == expected.sourceAccountID && context.sourceOrigin == expected.sourceOrigin &&
                context.requestID == expected.requestID && context.ticketDigest == expected.ticketDigest
        }
    }

    public struct SourceMovePasskeyAssertion: Sendable {
        public let credentialID: Data
        public let clientDataJSON: Data
        public let authenticatorData: Data
        public let signature: Data
        public let userHandle: Data

        public init(credentialID: Data, clientDataJSON: Data, authenticatorData: Data, signature: Data, userHandle: Data) {
            self.credentialID = credentialID
            self.clientDataJSON = clientDataJSON
            self.authenticatorData = authenticatorData
            self.signature = signature
            self.userHandle = userHandle
        }
    }

    public struct SourceMoveSubmission: Sendable {
        fileprivate let context: SourceMoveContext
        fileprivate let authorizationDigest: String
        fileprivate let input: SourceFinishInput
    }

    public struct SourceMoveFenceReceipt: Sendable {
        public let receipt: SignedAccountEnrollment
        public let sourceIdentity: MoveSigningIdentity
        public let stateRevision: Int64
        public let pendingOperations: Int
    }

    public func requestSourceMoveConfirmation(signedIn session: Session, context: SourceMoveContext) async throws -> SourceMoveChallenge {
        struct Input: Encodable { let previous: String; let requestId: String; let ticketDigest: String }
        struct Reply: Decodable {
            struct Options: Decodable {
                let challenge: String
                let rpId: String
                let timeout: Int64
                let userVerification: String
            }
            let publicKey: Options
            let expiresAt: Int64
        }
        try requireSourceSession(session, context)
        guard context.expiresAt > sourceMoveNow, context.expiresAt - sourceMoveNow <= 600_000 else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let input = Input(previous: context.predecessor, requestId: context.requestID, ticketDigest: context.ticketDigest)
        let reply: Reply = try await movePost("move-source/options", session: session, input: input)
        let options = reply.publicKey
        guard let nonce = Data(base64URL: options.challenge), nonce.count == 32, nonce.base64URL == options.challenge,
              options.rpId == relay.url.host, (1...60_000).contains(options.timeout), options.userVerification == "required",
              reply.expiresAt > sourceMoveNow else {
            throw RemoteError.invalidResponse
        }
        return SourceMoveChallenge(challenge: options.challenge, rpId: options.rpId, timeout: options.timeout,
                                   expiresAt: reply.expiresAt, context: context)
    }

    public func prepareSourceMoveSubmission(context: SourceMoveContext, challenge: SourceMoveChallenge,
                                            grant: SignedAccountEnrollment, authorization: SignedAccountEnrollment,
                                            assertion: SourceMovePasskeyAssertion, issuer: EnrollmentSigningIdentity,
                                            knownMembership: EnrollmentMembershipCheckpoint,
                                            recoveryInbox: RelayRecoveryInboxGeneration? = nil) throws -> SourceMoveSubmission {
        let exported = try grant.verify(SourceExportGrant.self, signer: issuer)
        let approved = try authorization.verify(SourceAuthorization.self, signer: context.authority)
        let issuerID = try issuer.id
        let grantDigest = try grant.digest(SourceExportGrant.self)
        if let recoveryInbox {
            guard recoveryInbox.account == context.anchor, recoveryInbox.relayOrigin == context.sourceOrigin,
                  recoveryInbox.relayAccountId == context.sourceAccountID.uuidString.lowercased(),
                  recoveryInbox.locationReceipt == context.location else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
        }
        guard relay.canonicalOrigin == context.sourceOrigin, challenge.matches(context),
              context.matches(exported), context.matches(approved), exported.challenge == challenge.challenge,
              approved.challenge == challenge.challenge, exported.issuerEndpointId == issuerID,
              approved.issuerEndpointId == issuerID, approved.issuerKey == issuer,
              approved.inboxGeneration == recoveryInbox?.generation,
              approved.grantDigest == grantDigest, approved.membershipHead == knownMembership.digest,
              CloudflareRelayFrame.isDigest(knownMembership.digest),
              (0...9_007_199_254_740_991).contains(knownMembership.sequence),
              (knownMembership.sequence != 0 || knownMembership.digest == context.anchor),
              approved.membershipSequence == knownMembership.sequence,
              approved.expiresAt > 0, approved.expiresAt <= exported.expiresAt,
              exported.expiresAt <= min(challenge.expiresAt, context.expiresAt) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let credential = try SourceCredential(assertion, challenge: challenge.challenge, origin: context.sourceOrigin)
        let input = SourceFinishInput(authorization: authorization, credential: credential, genesis: context.genesis,
                                      grant: grant, location: context.location, ticket: context.ticket)
        return try SourceMoveSubmission(context: context, authorizationDigest: authorization.digest(SourceAuthorization.self), input: input)
    }

    /// Retry with the same submission to recover a fence after a lost response.
    /// The Worker checks an exact replay before it checks the single-use assertion's expiry.
    public func finishSourceMove(signedIn session: Session, submission: SourceMoveSubmission,
                                 pinnedSourceIdentity: MoveSigningIdentity? = nil) async throws -> SourceMoveFenceReceipt {
        struct Reply: Decodable {
            let requestId: String
            let ticketDigest: String
            let stateRevision: Int64
            let pendingOperations: Int
            let receipt: SignedAccountEnrollment
        }
        let context = submission.context
        try requireSourceSession(session, context)
        if let pinnedSourceIdentity {
            guard pinnedSourceIdentity.origin == context.sourceOrigin else { throw RemoteError.wrongPeer }
            let published = try await moveSigningIdentity()
            guard published.signingKey == pinnedSourceIdentity.signingKey else { throw RemoteError.wrongPeer }
        }
        let reply: Reply = try await movePost("move-source/finish", session: session, input: submission.input)
        guard reply.requestId == context.requestID, reply.ticketDigest == context.ticketDigest,
              (0...9_007_199_254_740_991).contains(reply.stateRevision), (0...512).contains(reply.pendingOperations) else {
            throw RemoteError.invalidResponse
        }
        let source: MoveSigningIdentity
        if let pinnedSourceIdentity { source = pinnedSourceIdentity }
        else { source = try await moveSigningIdentity() }
        let cut = try reply.receipt.verify(AccountRelayMoveSourceFence.self, signer: source.signingKey)
        guard cut.account == context.anchor, cut.previous == context.predecessor, cut.requestId == reply.requestId,
              cut.sourceAccountId == context.sourceAccountID.uuidString.lowercased(), cut.sourceOrigin == context.sourceOrigin,
              cut.ticketDigest == reply.ticketDigest, cut.authorizationDigest == submission.authorizationDigest,
              cut.stateRevision == reply.stateRevision, cut.pendingOperations == reply.pendingOperations else {
            throw RemoteError.invalidResponse
        }
        return SourceMoveFenceReceipt(receipt: reply.receipt, sourceIdentity: source, stateRevision: reply.stateRevision,
                                      pendingOperations: reply.pendingOperations)
    }

    public func abortSourceMove(signedIn session: Session, context: SourceMoveContext, abort: SignedAccountEnrollment) async throws {
        struct Input: Encodable { let abort: SignedAccountEnrollment; let genesis: SignedAccountEnrollment }
        struct Reply: Decodable { let requestId: String; let aborted: Bool }
        try requireSourceSession(session, context)
        let receipt = try abort.verify(SourceAbort.self, signer: context.authority)
        guard context.matches(receipt) else { throw AccountEnrollmentError.invalidCheckpoint }
        let reply: Reply = try await movePost("move-source/abort", session: session, input: Input(abort: abort, genesis: context.genesis))
        guard reply.requestId == context.requestID, reply.aborted else { throw RemoteError.invalidResponse }
    }

    private func requireSourceSession(_ session: Session, _ context: SourceMoveContext) throws {
        guard session.accountId == context.sourceAccountID, relay.canonicalOrigin == context.sourceOrigin else {
            throw RemoteError.authenticationRequired
        }
    }
}

private var sourceMoveNow: Int64 { Int64(Date.now.timeIntervalSince1970 * 1_000) }

private protocol SourceMoveFields {
    var account: String { get }
    var previous: String { get }
    var requestId: String { get }
    var sourceAccountId: String { get }
    var sourceOrigin: String { get }
    var ticketDigest: String { get }
}

private extension CloudflareRelayClient.SourceMoveContext {
    func matches(_ value: some SourceMoveFields) -> Bool {
        value.account == anchor && value.previous == predecessor && value.requestId == requestID &&
            value.sourceAccountId == sourceAccountID.uuidString.lowercased() && value.sourceOrigin == sourceOrigin &&
            value.ticketDigest == ticketDigest
    }
}

private struct SourceExportGrant: AccountEnrollmentStatement, SourceMoveFields {
    static let signingPurpose = "relay-move-export"
    let account: String
    let challenge: String
    let expiresAt: Int64
    let issuerEndpointId: String
    let previous: String
    let requestId: String
    let sourceAccountId: String
    let sourceOrigin: String
    let ticketDigest: String
}

private struct SourceAuthorization: AccountEnrollmentStatement, SourceMoveFields {
    static let signingPurpose = "relay-move-source-authorization"
    let account: String
    let challenge: String
    let expiresAt: Int64
    let grantDigest: String
    let inboxGeneration: String?
    let issuerEndpointId: String
    let issuerKey: EnrollmentSigningIdentity
    let membershipHead: String
    let membershipSequence: Int64
    let previous: String
    let requestId: String
    let sourceAccountId: String
    let sourceOrigin: String
    let ticketDigest: String
}

private struct SourceAbort: AccountEnrollmentStatement, SourceMoveFields {
    static let signingPurpose = "relay-move-source-abort"
    let account: String
    let previous: String
    let requestId: String
    let sourceAccountId: String
    let sourceOrigin: String
    let ticketDigest: String
}

private struct SourceFinishInput: Encodable, Sendable {
    let authorization: SignedAccountEnrollment
    let credential: SourceCredential
    let genesis: SignedAccountEnrollment
    let grant: SignedAccountEnrollment
    let location: SignedAccountEnrollment
    let ticket: SignedAccountEnrollment
}

private struct SourceCredential: Encodable, Sendable {
    struct Response: Encodable, Sendable {
        let clientDataJSON: String
        let authenticatorData: String
        let signature: String
        let userHandle: String
    }
    let id: String
    let rawId: String
    let type = "public-key"
    let response: Response

    init(_ assertion: CloudflareRelayClient.SourceMovePasskeyAssertion, challenge: String, origin: String) throws {
        struct ClientData: Decodable {
            let type: String
            let challenge: String
            let origin: String
            let crossOrigin: Bool?
        }
        guard (1...1_023).contains(assertion.credentialID.count), (1...8_192).contains(assertion.clientDataJSON.count),
              (37...8_192).contains(assertion.authenticatorData.count), (1...4_096).contains(assertion.signature.count),
              assertion.userHandle.count == 32,
              let client = try? JSONDecoder().decode(ClientData.self, from: assertion.clientDataJSON),
              client.type == "webauthn.get", client.challenge == challenge, client.origin == origin, client.crossOrigin != true else {
            throw RemoteError.invalidMessage
        }
        id = assertion.credentialID.base64URL
        rawId = id
        response = Response(clientDataJSON: assertion.clientDataJSON.base64URL, authenticatorData: assertion.authenticatorData.base64URL,
                            signature: assertion.signature.base64URL, userHandle: assertion.userHandle.base64URL)
    }
}
