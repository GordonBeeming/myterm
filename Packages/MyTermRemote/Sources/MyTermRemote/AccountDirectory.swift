import CryptoKit
import Foundation

public struct DirectoryEpochProposal: AccountEnrollmentStatement, Equatable {
    public static let signingPurpose = "directory-epoch-proposal"
    public let account: String
    public let actor: EnrollmentSigningIdentity
    public let expectedEpoch: Int64
    public let membershipHead: String
    public let membershipSequence: Int64
    public let recipientsDigest: String
    public let snapshotDigest: String
}

public struct DirectoryEpochReceipt: AccountEnrollmentStatement {
    public static let signingPurpose = "directory-epoch-receipt"
    public let epoch: Int64
    public let proposal: DirectoryEpochProposal
}

public enum AccountDirectory {
    private static let maxEpoch: Int64 = 9_007_199_254_740_991
    private static let maxDirectoryBytes = 8 * 1_024 * 1_024
    private static let maxSnapshotBytes = 12 * 1_024 * 1_024

    public struct Prepared: Sendable {
        public let snapshot: Data
        public let proposal: SignedAccountEnrollment
    }

    private struct Publication: Codable {
        let receipt: SignedAccountEnrollment
        let snapshot: Data
    }

    private struct MoveRecord: Codable {
        let ciphertext: String
        let epoch: Int64
    }

    private struct MoveSection: Codable {
        let records: [MoveRecord]
        let version: Int
    }

    private struct Header: Codable, Equatable {
        let account: String
        let authorEndpointId: String
        let epoch: Int64
        let membershipHead: String
        let membershipSequence: Int64
    }

    private struct Envelope: Codable {
        let ciphertext: Data
        let encapsulatedKey: Data
        let endpointId: String
    }

    private struct Snapshot: Codable {
        let ciphertext: Data
        let envelopes: [Envelope]
        let header: Header
    }

    private struct Recipient: Encodable {
        let agreementKey: String
        let endpointId: String
    }

    private struct EnvelopeContext: Encodable {
        let ciphertextDigest: String
        let endpointId: String
        let header: Header
    }

    public static func prepare(
        _ directory: Data, expectedEpoch: Int64, membership: EnrollmentMembershipStore,
        signingKey: Curve25519.Signing.PrivateKey, agreementKey: P256.KeyAgreement.PrivateKey
    ) async throws -> Prepared {
        guard !directory.isEmpty, directory.count <= maxDirectoryBytes, (0..<maxEpoch).contains(expectedEpoch) else {
            throw RemoteError.invalidMessage
        }
        let member = try await membership.directoryEncryptionState()
        let author = EnrollmentSigningIdentity(signingKey.publicKey)
        let authorId = try author.id
        guard let registration = member.keys[authorId],
              try registration.agreementPublicKey.x963Representation == agreementKey.publicKey.x963Representation else {
            throw RemoteError.wrongPeer
        }
        let header = Header(account: member.account, authorEndpointId: authorId, epoch: expectedEpoch + 1,
            membershipHead: member.checkpoint.digest, membershipSequence: member.checkpoint.sequence)
        let contentKey = SymmetricKey(size: .bits256)
        let cipher = try AES.GCM.seal(directory, using: contentKey, authenticating: encoded(header, purpose: "directory-content"))
        guard let ciphertext = cipher.combined else { throw RemoteError.invalidMessage }
        let digest = hash(ciphertext)
        let envelopes = try member.keys.sorted { $0.key < $1.key }.map { endpointId, registration in
            let context = try encoded(EnvelopeContext(ciphertextDigest: digest, endpointId: endpointId, header: header), purpose: "directory-envelope")
            var sender = try HPKE.Sender(recipientKey: registration.agreementPublicKey,
                ciphersuite: .P256_SHA256_AES_GCM_256, info: context, authenticatedBy: agreementKey)
            let wrapped = try contentKey.withUnsafeBytes { try sender.seal(Data($0), authenticating: context) }
            return Envelope(ciphertext: wrapped, encapsulatedKey: sender.encapsulatedKey, endpointId: endpointId)
        }
        let snapshot = try canonical(Snapshot(ciphertext: ciphertext, envelopes: envelopes, header: header))
        guard snapshot.count <= maxSnapshotBytes else { throw RemoteError.messageTooLarge }
        let proposal = try SignedAccountEnrollment(DirectoryEpochProposal(account: member.account, actor: author,
            expectedEpoch: expectedEpoch, membershipHead: header.membershipHead, membershipSequence: header.membershipSequence,
            recipientsDigest: recipientsDigest(member.keys), snapshotDigest: hash(snapshot)), signer: signingKey)
        return Prepared(snapshot: snapshot, proposal: proposal)
    }

    public static func open(
        _ data: Data, receipt signedReceipt: SignedAccountEnrollment, binding: EnrollmentAccountBinding,
        pinnedAnchor: String, minimumEpoch: Int64, membership: EnrollmentMembershipStore,
        endpoint: EnrollmentSigningIdentity, agreementKey: P256.KeyAgreement.PrivateKey
    ) async throws -> Data {
        guard data.count <= maxSnapshotBytes else { throw RemoteError.messageTooLarge }
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let receipt = try signedReceipt.verify(DirectoryEpochReceipt.self, signer: authority)
        let proposal = receipt.proposal
        let member = try await membership.directoryEncryptionState()
        guard proposal.account == member.account, member.account == pinnedAnchor else { throw AccountEnrollmentError.wrongAccount }
        guard (0..<maxEpoch).contains(proposal.expectedEpoch), receipt.epoch == proposal.expectedEpoch + 1,
              receipt.epoch >= minimumEpoch, proposal.membershipSequence == member.checkpoint.sequence,
              proposal.membershipHead == member.checkpoint.digest,
              try proposal.recipientsDigest == recipientsDigest(member.keys), proposal.snapshotDigest == hash(data) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        let endpointId = try endpoint.id
        let authorId = try proposal.actor.id
        let header = Header(account: pinnedAnchor, authorEndpointId: authorId, epoch: receipt.epoch,
            membershipHead: proposal.membershipHead, membershipSequence: proposal.membershipSequence)
        guard snapshot.header == header, try canonical(snapshot) == data,
              snapshot.envelopes.map(\.endpointId) == member.keys.keys.sorted(),
              let author = member.keys[authorId], let own = member.keys[endpointId],
              try own.agreementPublicKey.x963Representation == agreementKey.publicKey.x963Representation,
              let envelope = snapshot.envelopes.first(where: { $0.endpointId == endpointId }),
              envelope.encapsulatedKey.count == 65, envelope.ciphertext.count == 48 else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let context = try encoded(EnvelopeContext(ciphertextDigest: hash(snapshot.ciphertext), endpointId: endpointId, header: header), purpose: "directory-envelope")
        var recipient = try HPKE.Recipient(privateKey: agreementKey, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: context, encapsulatedKey: envelope.encapsulatedKey, authenticatedBy: author.agreementPublicKey)
        let key = try recipient.open(envelope.ciphertext, authenticating: context)
        guard key.count == 32 else { throw AccountEnrollmentError.invalidArtifact }
        let directory = try AES.GCM.open(AES.GCM.SealedBox(combined: snapshot.ciphertext), using: SymmetricKey(data: key),
            authenticating: encoded(header, purpose: "directory-content"))
        try await membership.rememberDirectoryEpoch(receipt, signed: signedReceipt)
        return directory
    }

    public static func moveSection(
        _ prepared: Prepared, receipt signedReceipt: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, membership: EnrollmentMembershipStore
    ) async throws -> Data {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let receipt = try signedReceipt.verify(DirectoryEpochReceipt.self, signer: authority)
        let proposal = try prepared.proposal.verify(DirectoryEpochProposal.self, signer: receipt.proposal.actor)
        let member = try await membership.directoryEncryptionState()
        guard receipt.proposal == proposal, member.account == pinnedAnchor, proposal.account == pinnedAnchor,
              (0..<maxEpoch).contains(proposal.expectedEpoch), receipt.epoch == proposal.expectedEpoch + 1,
              member.checkpoint.sequence == proposal.membershipSequence, member.checkpoint.digest == proposal.membershipHead,
              try proposal.recipientsDigest == recipientsDigest(member.keys),
              proposal.snapshotDigest == hash(prepared.snapshot), prepared.snapshot.count <= maxSnapshotBytes else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let publication = try canonical(Publication(receipt: signedReceipt, snapshot: prepared.snapshot))
        try await membership.rememberDirectoryEpoch(receipt, signed: signedReceipt)
        return try canonical(MoveSection(records: [MoveRecord(ciphertext: publication.base64URL, epoch: receipt.epoch)], version: 1))
    }

    static func verifiedMoveReceiptDigest(_ bytes: Data, authority: EnrollmentSigningIdentity,
                                          account: String, membership: EnrollmentMembershipCheckpoint) throws -> String {
        let section = try JSONDecoder().decode(MoveSection.self, from: bytes)
        guard section.version == 1, section.records.count == 1, let record = section.records.first,
              let publicationBytes = Data(base64URL: record.ciphertext), publicationBytes.base64URL == record.ciphertext,
              try canonical(section) == bytes else { throw AccountEnrollmentError.invalidArtifact }
        let publication = try JSONDecoder().decode(Publication.self, from: publicationBytes)
        let receipt = try publication.receipt.verify(DirectoryEpochReceipt.self, signer: authority)
        guard try canonical(publication) == publicationBytes,
              (0..<maxEpoch).contains(receipt.proposal.expectedEpoch), receipt.epoch == receipt.proposal.expectedEpoch + 1,
              receipt.epoch == record.epoch, receipt.proposal.account == account,
              receipt.proposal.membershipHead == membership.digest, receipt.proposal.membershipSequence == membership.sequence,
              !publication.snapshot.isEmpty, publication.snapshot.count <= maxSnapshotBytes,
              receipt.proposal.snapshotDigest == hash(publication.snapshot) else { throw AccountEnrollmentError.invalidCheckpoint }
        return try publication.receipt.digest(DirectoryEpochReceipt.self)
    }

    private static func recipientsDigest(_ registrations: [String: DirectoryAgreementRegistration]) throws -> String {
        let recipients = registrations.sorted { $0.key < $1.key }.map { Recipient(agreementKey: $0.value.agreementKey, endpointId: $0.key) }
        return hash(try encoded(recipients, purpose: "directory-recipients"))
    }

    private static func hash(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private static func encoded(_ value: some Encodable, purpose: String) throws -> Data {
        try Data("myterm-account-v1:\(purpose)\u{0}".utf8) + canonical(value)
    }

    private static func canonical(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }
}
