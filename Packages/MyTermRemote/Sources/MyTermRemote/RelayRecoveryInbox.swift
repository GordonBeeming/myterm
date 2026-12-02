import CryptoKit
import Foundation

/// An immutable submission retained by the native outbox until it is queued.
public struct RelayRecoveryInboxSubmission: Codable, Equatable, Sendable {
    let account: String
    let generation: String
    let issuerEndpointID: String
    let operationID: Data
    let targetEndpointID: String
    let expiresAt: Int64
    let frame: Data
}

/// The inbox generation authorized for an independently selected recovery location.
public struct RelayRecoveryInboxGeneration: Sendable {
    public let account: String
    public let generation: String
    let relayOrigin: String
    let relayAccountId: String
    let locationReceipt: SignedAccountEnrollment
    private let membership: EnrollmentMembershipCheckpoint

    public init(commit: SignedAccountEnrollment, selectedLocation: SignedAccountEnrollment,
                binding: EnrollmentAccountBinding, pinnedAnchor: String) throws {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let recovered = try commit.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try selectedLocation.verify(EnrollmentRelayLocation.self, signer: authority)
        guard recovered.account == pinnedAnchor, location.account == pinnedAnchor,
              selectedLocation == recovered.location, recovered.previous == location.previous,
              CloudflareRelayFrame.isDigest(location.previous), location.previous != pinnedAnchor,
              (1...Self.maximumWireInteger).contains(location.sequence),
              EnrollmentRelayLocation.accepts(origin: location.relayOrigin, accountID: location.relayAccountId),
              CloudflareRelayFrame.isDigest(recovered.ticketDigest),
              CloudflareRelayFrame.isDigest(recovered.membershipHead),
              (0...Self.maximumWireInteger).contains(recovered.membershipSequence),
              (recovered.membershipSequence == 0) == (recovered.membershipHead == pinnedAnchor),
              recovered.inboxGeneration == AccountRelayRecoveryManifest.inboxGeneration(for: recovered.ticketDigest) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        self.init(account: pinnedAnchor, generation: recovered.inboxGeneration, location: location, receipt: selectedLocation,
            membership: .init(sequence: recovered.membershipSequence, digest: recovered.membershipHead))
    }

    private init(account: String, generation: String, location: EnrollmentRelayLocation, receipt: SignedAccountEnrollment,
                 membership: EnrollmentMembershipCheckpoint) {
        self.account = account
        self.generation = generation
        relayOrigin = location.relayOrigin
        relayAccountId = location.relayAccountId
        locationReceipt = receipt
        self.membership = membership
    }

    /// Carries the generation across one verified live-source move. The caller provides its
    /// independently selected successor, and must verify destination activation before connecting.
    public func followingLiveMove(_ commit: SignedAccountEnrollment, selectedLocation: SignedAccountEnrollment,
                                  binding: EnrollmentAccountBinding) throws -> Self {
        let location = try AccountRelayMoveCommit.verifiedContinuation(commit, following: locationReceipt, binding: binding,
            pinnedAnchor: account, knownMembership: membership)
        let ordered = try commit.read(AccountRelayMoveCommit.self)
        guard selectedLocation == ordered.location,
              ordered.inboxGeneration == generation,
              (ordered.membershipSequence == 0) == (ordered.membershipHead == account) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        return Self(account: account, generation: generation, location: location, receipt: selectedLocation,
            membership: .init(sequence: ordered.membershipSequence, digest: ordered.membershipHead))
    }

    /// Verifies the signed generation and relay metadata. The caller supplies the
    /// currently approved issuer key and must still authenticate the private operation content.
    public func verify(_ entry: CloudflareRelayClient.PendingOperation, target: CloudflareRelayEndpointKey,
                       approvedIssuer: EnrollmentSigningIdentity) throws -> Data {
        guard entry.ciphertext.first == Self.version,
              (Self.headerSize + 1...Self.maximumFrameSize).contains(entry.ciphertext.count),
              entry.expiresAt > Int64(Date.now.timeIntervalSince1970 * 1_000),
              try approvedIssuer.id == entry.issuerEndpointID else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let signature = Data(entry.ciphertext.dropFirst().prefix(Self.signatureSize))
        let ciphertext = Data(entry.ciphertext.dropFirst(Self.headerSize))
        let message = try Self.transcript(account: account, generation: generation, operationID: entry.operationID, issuer: entry.issuerEndpointID,
            target: target.endpointID, expiresAt: entry.expiresAt, ciphertext: ciphertext)
        guard try approvedIssuer.publicKey().isValidSignature(signature, for: message) else {
            throw AccountEnrollmentError.invalidSignature
        }
        return ciphertext
    }

    /// Prepare once for an approved operation. Persist this submission and reuse it on every retry.
    public func prepareSubmission(_ ciphertext: Data, operationID: Data, target: String, expiresAt: Int64,
                                  issuer: CloudflareRelayEndpointKey) throws -> RelayRecoveryInboxSubmission {
        let message = try Self.transcript(account: account, generation: generation, operationID: operationID, issuer: issuer.endpointID,
            target: target, expiresAt: expiresAt, ciphertext: ciphertext)
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: issuer.rawRepresentation)
        let frame = try Data([Self.version]) + key.signature(for: message) + ciphertext
        return RelayRecoveryInboxSubmission(account: account, generation: generation, issuerEndpointID: issuer.endpointID,
            operationID: operationID, targetEndpointID: target, expiresAt: expiresAt, frame: frame)
    }

    private static let version: UInt8 = 1
    private static let signatureSize = 64
    private static let headerSize = 1 + signatureSize
    private static let maximumFrameSize = 8 * 1_024
    private static let maximumWireInteger: Int64 = 9_007_199_254_740_991

    private struct Fields: Encodable {
        let account: String
        let expiresAt: Int64
        let generation: String
        let issuerEndpointId: String
        let operationId: String
        let payloadDigest: String
        let targetEndpointId: String
    }

    static func transcript(account: String, generation: String, operationID: Data, issuer: String,
                           target: String, expiresAt: Int64, ciphertext: Data) throws -> Data {
        guard operationID.count == 16, CloudflareRelayFrame.isDigest(account), CloudflareRelayFrame.isDigest(generation),
              CloudflareRelayFrame.isDigest(issuer), CloudflareRelayFrame.isDigest(target),
              (1...Self.maximumWireInteger).contains(expiresAt),
              (1...Self.maximumFrameSize - Self.headerSize).contains(ciphertext.count) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let digest = SHA256.hash(data: ciphertext).map { String(format: "%02x", $0) }.joined()
        let fields = Fields(account: account, expiresAt: expiresAt, generation: generation, issuerEndpointId: issuer,
            operationId: operationID.base64URL, payloadDigest: digest, targetEndpointId: target)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try Data("myterm-account-v1:relay-recovery-inbox-entry\u{0}".utf8) + encoder.encode(fields)
    }
}
