import CryptoKit
import Foundation

struct AccountRelayMoveSourceFence: AccountEnrollmentStatement {
    static let signingPurpose = "relay-move-source-fence"
    let account: String
    let authorizationDigest: String
    let pendingOperations: Int
    let previous: String
    let requestId: String
    let sourceAccountId: String
    let sourceOrigin: String
    let stateRevision: Int64
    let ticketDigest: String
}

struct AccountRelayMoveTicket: AccountEnrollmentStatement {
    static let signingPurpose = "relay-move-ticket"
    let account: String
    let destinationAccountId: String
    let destinationOrigin: String
    let expiresAt: Int64
    let previous: String
    let requestId: String
    let requiredFeatures: [String]
    let signingKey: EnrollmentSigningIdentity
    let sourceOrigin: String
    let transferKey: String
    let transferSuite: String
}

struct AccountRelayMoveManifest: AccountEnrollmentStatement {
    struct RelayStorageDigests: Codable, Equatable, Sendable {
        let currentState: String
        let inboxAcknowledgements: String
        let pendingOperations: String
    }

    static let signingPurpose = "relay-move-source-manifest"
    let account: String
    let authorizationDigest: String
    let chunks: [AccountRelayMoveSealer.Transfer.Chunk]
    let fenceDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let previous: String
    let relayStorageDigests: RelayStorageDigests
    let requestId: String
    let sections: [AccountRelayMoveSealer.Transfer.SectionDescriptor]
    let sourceAccountId: String
    let sourceOrigin: String
    let ticketDigest: String

    func matches(_ transfer: AccountRelayMoveSealer.Transfer) -> Bool {
        requestId == transfer.requestId && ticketDigest == transfer.ticketDigest &&
            chunks == transfer.chunks && sections == transfer.sections &&
            relayStorageDigests.currentState == transfer.sectionDigests.first(where: { $0.kind == "currentState" })?.plaintextDigest &&
            relayStorageDigests.inboxAcknowledgements == transfer.sectionDigests.first(where: { $0.kind == "inboxAcknowledgements" })?.plaintextDigest &&
            relayStorageDigests.pendingOperations == transfer.sectionDigests.first(where: { $0.kind == "pendingOperations" })?.plaintextDigest
    }
}

struct AccountRelayMovePrepared: AccountEnrollmentStatement {
    static let signingPurpose = "relay-move-prepared"
    let account: String
    let authorizationDigest: String
    let destinationAccountId: String
    let destinationOrigin: String
    let directoryReceiptDigest: String
    let expiresAt: Int64
    let fenceDigest: String
    let manifestDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let previous: String
    let requestId: String
    let snapshotDigest: String
    let ticketDigest: String
}

public struct AccountRelayMoveSealer: Sendable {
    public enum Section: String, CaseIterable, Hashable, Sendable {
        case currentState, directory, enrollmentAllocations, inboxAcknowledgements, membership,
             pendingOperations, relayConfiguration, routingProjection
    }

    public struct Transfer: Sendable {
        public struct Chunk: Codable, Equatable, Sendable {
            public let digest: String
            public let size: Int
        }

        public struct SectionDescriptor: Codable, Equatable, Sendable {
            public let checkpoint: String
            public let digest: String
            public let firstChunk: Int
            public let kind: String
            public let lastChunk: Int
            public let records: Int
        }

        public struct SectionDigest: Codable, Equatable, Sendable {
            public let kind: String
            public let plaintextDigest: String
        }

        public let requestId: String
        public let ticketDigest: String
        public let chunks: [Chunk]
        public let sections: [SectionDescriptor]
        public let sectionDigests: [SectionDigest]
        public let directoryReceiptDigest: String
        public let snapshotDigest: String
        public let ciphertext: [Data]
    }

    private let key: Data
    private let authority: EnrollmentSigningIdentity
    private let ticket: AccountRelayMoveTicket
    private let fence: AccountRelayMoveSourceFence
    private let fenceDigest: String
    private struct Context: Encodable {
        let account: String
        let authorizationDigest: String
        let destinationAccountId: String
        let destinationOrigin: String
        let fenceDigest: String
        let previous: String
        let requestId: String
        let section: String
        let sourceAccountId: String
        let sourceOrigin: String
        let ticketDigest: String
    }

    public init(
        ticket signed: SignedAccountEnrollment, fence signedFence: SignedAccountEnrollment,
        destination: CloudflareRelayClient.MoveSigningIdentity, source: CloudflareRelayClient.MoveSigningIdentity,
        destinationAccountID: UUID, binding: EnrollmentAccountBinding, location: SignedAccountEnrollment,
        pinnedAnchor: String, requestID: String
    ) throws {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let current = try location.verify(EnrollmentRelayLocation.self, signer: authority)
        let ticket = try signed.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let fence = try signedFence.verify(AccountRelayMoveSourceFence.self, signer: source.signingKey)
        let before = try location.digest(EnrollmentRelayLocation.self)
        let ticketDigest = try signed.digest(AccountRelayMoveTicket.self)
        let now = Date.now.timeIntervalSince1970 * 1_000
        guard current.account == pinnedAnchor, ticket.account == pinnedAnchor, fence.account == pinnedAnchor,
              source.origin == current.relayOrigin, source.origin == ticket.sourceOrigin, source.origin == fence.sourceOrigin,
              destination.origin == ticket.destinationOrigin, ticket.destinationAccountId == destinationAccountID.uuidString.lowercased(),
              fence.sourceAccountId == current.relayAccountId, ticket.previous == before, fence.previous == before,
              ticket.requestId == requestID, fence.requestId == requestID, fence.ticketDigest == ticketDigest,
              ticket.signingKey == destination.signingKey, Double(ticket.expiresAt) > now,
              Double(ticket.expiresAt) <= now + 600_000, CloudflareRelayFrame.isDigest(requestID),
              CloudflareRelayFrame.isDigest(fence.authorizationDigest),
              ticket.transferSuite == "HPKE-P256-HKDF-SHA256-AES-256-GCM",
              let bytes = Data(base64URL: ticket.transferKey), bytes.count == 65, bytes.base64URL == ticket.transferKey else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        _ = try P256.KeyAgreement.PublicKey(x963Representation: bytes)
        key = bytes
        self.authority = authority
        self.ticket = ticket
        self.fence = fence
        fenceDigest = try signedFence.digest(AccountRelayMoveSourceFence.self)
    }

    /// Seals one exact canonical section to the destination ticket. Private account
    /// sections passed here already carry their endpoint encryption.
    public func seal(_ plaintext: Data, as section: Section) throws -> Data {
        guard !plaintext.isEmpty, plaintext.count <= 16 * 1_024 * 1_024 else { throw RemoteError.messageTooLarge }
        guard Double(ticket.expiresAt) > Date.now.timeIntervalSince1970 * 1_000 else { throw RemoteError.invalidMessage }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let context = Context(account: ticket.account, authorizationDigest: fence.authorizationDigest,
            destinationAccountId: ticket.destinationAccountId, destinationOrigin: ticket.destinationOrigin,
            fenceDigest: fenceDigest, previous: ticket.previous, requestId: ticket.requestId, section: section.rawValue,
            sourceAccountId: fence.sourceAccountId, sourceOrigin: fence.sourceOrigin, ticketDigest: fence.ticketDigest)
        let aad = try Data("myterm-account-v1:relay-move-section-aad\u{0}".utf8) + encoder.encode(context)
        return try Self.sealFrame(plaintext, recipientKey: P256.KeyAgreement.PublicKey(x963Representation: key),
            aad: aad, info: Data("myterm-account-v1:relay-move-section-hpke\u{0}".utf8))
    }

    static func sealFrame(_ plaintext: Data, recipientKey: P256.KeyAgreement.PublicKey,
                          aad: Data, info: Data) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: recipientKey,
            ciphersuite: .P256_SHA256_AES_GCM_256, info: info)
        let ciphertext = try sender.seal(plaintext, authenticating: aad)
        guard sender.encapsulatedKey.count == 65, let length = UInt32(exactly: ciphertext.count) else {
            throw RemoteError.invalidMessage
        }
        let lengthBytes = withUnsafeBytes(of: length.bigEndian) { Data($0) }
        return Data([1]) + sender.encapsulatedKey + lengthBytes + ciphertext
    }

    public func prepareTransfer(_ sections: [Section: Data], membership: EnrollmentMembershipCheckpoint) throws -> Transfer {
        guard Set(sections.keys) == Set(Section.allCases), CloudflareRelayFrame.isDigest(membership.digest),
              (0...9_007_199_254_740_990).contains(membership.sequence) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        guard let directory = sections[.directory], directory.count <= 6 * 1_024 * 1_024 else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let directoryReceiptDigest = try AccountDirectory.verifiedMoveReceiptDigest(directory, authority: authority,
            account: ticket.account, membership: membership)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var descriptors: [Transfer.SectionDescriptor] = []
        var digests: [Transfer.SectionDigest] = []
        var chunks: [Transfer.Chunk] = []
        var ciphertext: [Data] = []
        func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        for section in Section.allCases {
            guard let bytes = sections[section], bytes.count <= 6 * 1_024 * 1_024,
                  let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any], object["version"] as? Int == 1 else {
                throw AccountEnrollmentError.invalidArtifact
            }
            let records: Int
            if section == .currentState {
                guard let record = object["record"] else { throw AccountEnrollmentError.invalidArtifact }
                records = record is NSNull ? 0 : 1
                guard records == (fence.stateRevision == 0 ? 0 : 1) else { throw AccountEnrollmentError.invalidArtifact }
            } else {
                guard let values = object["records"] as? [Any] else { throw AccountEnrollmentError.invalidArtifact }
                records = values.count
            }
            if section == .pendingOperations && records != fence.pendingOperations ||
                section == .membership && Int64(records) != membership.sequence + 1 {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            let frame = try seal(bytes, as: section)
            let first = chunks.count
            let maximumChunk = 48 * 1_024
            for offset in stride(from: 0, to: frame.count, by: maximumChunk) {
                guard chunks.count < 128 else { throw RemoteError.messageTooLarge }
                let part = frame.subdata(in: offset..<min(frame.count, offset + maximumChunk))
                ciphertext.append(part)
                chunks.append(Transfer.Chunk(digest: hash(part), size: part.count))
            }
            let matched = try encoder.encode(Array(chunks[first...]))
            let digest = hash(Data("myterm-account-v1:relay-move-source-section\u{0}".utf8) + matched)
            descriptors.append(Transfer.SectionDescriptor(checkpoint: membership.digest, digest: digest,
                firstChunk: first, kind: section.rawValue, lastChunk: chunks.count - 1, records: records))
            digests.append(Transfer.SectionDigest(kind: section.rawValue, plaintextDigest: hash(bytes)))
        }
        let snapshotDigest = try hash(Data("myterm-account-v1:relay-move-installation-sections\u{0}".utf8) + encoder.encode(digests))
        return Transfer(requestId: fence.requestId, ticketDigest: fence.ticketDigest, chunks: chunks, sections: descriptors,
                        sectionDigests: digests, directoryReceiptDigest: directoryReceiptDigest, snapshotDigest: snapshotDigest,
                        ciphertext: ciphertext)
    }
}

public struct AccountRelayMoveCommit: AccountEnrollmentStatement, Equatable {
    public static let signingPurpose = "relay-move-commit"

    public let account: String
    public let directoryReceiptDigest: String
    public let fenceDigest: String
    public let inboxGeneration: String?
    public let location: SignedAccountEnrollment
    public let manifestDigest: String
    public let membershipHead: String
    public let membershipSequence: Int64
    public let preparedDigest: String
    public let previous: String
    public let requestId: String
    public let snapshotDigest: String
    public let ticketDigest: String

    /// Verifies where the ordering authority committed the account. A connection still requires
    /// independent confirmation that the destination activated this exact commit.
    public static func verifiedContinuation(
        _ signed: SignedAccountEnrollment, following previousLocation: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, knownMembership: EnrollmentMembershipCheckpoint
    ) throws -> EnrollmentRelayLocation {
        let signer = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let commit = try signed.verify(Self.self, signer: signer)
        let previous = try previousLocation.verify(EnrollmentRelayLocation.self, signer: signer)
        let next = try commit.location.verify(EnrollmentRelayLocation.self, signer: signer)
        guard commit.account == pinnedAnchor, previous.account == pinnedAnchor, next.account == pinnedAnchor else {
            throw AccountEnrollmentError.wrongAccount
        }
        guard let source = try? previousLocation.digest(EnrollmentRelayLocation.self),
              source == commit.previous, source == next.previous,
              (0..<9_007_199_254_740_991).contains(previous.sequence), next.sequence == previous.sequence + 1,
              (previous.sequence == 0) == (previous.previous == pinnedAnchor),
              EnrollmentRelayLocation.accepts(origin: previous.relayOrigin, accountID: previous.relayAccountId),
              EnrollmentRelayLocation.accepts(origin: next.relayOrigin, accountID: next.relayAccountId),
              next.relayOrigin != previous.relayOrigin || next.relayAccountId != previous.relayAccountId,
              (0...9_007_199_254_740_991).contains(knownMembership.sequence),
              (knownMembership.sequence...9_007_199_254_740_991).contains(commit.membershipSequence),
              commit.inboxGeneration.map(CloudflareRelayFrame.isDigest) ?? true,
              commit.membershipSequence != knownMembership.sequence || commit.membershipHead == knownMembership.digest,
              [commit.directoryReceiptDigest, commit.fenceDigest, commit.manifestDigest, commit.membershipHead, commit.preparedDigest,
               commit.snapshotDigest,
               commit.requestId, commit.ticketDigest, previous.previous, knownMembership.digest]
                .allSatisfy(CloudflareRelayFrame.isDigest) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        return next
    }
}
