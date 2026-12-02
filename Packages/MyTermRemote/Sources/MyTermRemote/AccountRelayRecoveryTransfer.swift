import CryptoKit
import Foundation

struct AccountRelayRecoveryWriteFence: AccountEnrollmentStatement {
    static let signingPurpose = "relay-write-fence"
    let account: String
    let deadline: Int64
    let fencedAt: Int64
    let locationDigest: String
    let locationSequence: Int64
    let relayAccountId: String
    let relayOrigin: String
    let requestId: String
    let stopDigest: String
    let ticketDigest: String
}

struct AccountRelayRecoveryPrepared: AccountEnrollmentStatement, Equatable {
    static let signingPurpose = "relay-move-recovery-prepared"
    let account: String
    let consentDigest: String
    let destinationAccountId: String
    let destinationOrigin: String
    let directoryReceiptDigest: String
    let expiresAt: Int64
    let fenceDigest: String
    let inboxGeneration: String
    let manifestDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let previous: String
    let requestId: String
    let snapshotDigest: String
    let ticketDigest: String
}

struct AccountRelayRecoveryCommit: AccountEnrollmentStatement {
    static let signingPurpose = "relay-move-recovery-commit"
    let account: String
    let consentDigest: String
    let directoryReceiptDigest: String
    let fenceDigest: String
    let inboxGeneration: String
    let location: SignedAccountEnrollment
    let manifestDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let preparedDigest: String
    let previous: String
    let requestId: String
    let snapshotDigest: String
    let ticketDigest: String

    func validatePredecessor(_ previousLocation: SignedAccountEnrollment, successor: EnrollmentRelayLocation,
                             authority: EnrollmentSigningIdentity, knownMembership: EnrollmentMembershipCheckpoint) throws {
        let source = try previousLocation.verify(EnrollmentRelayLocation.self, signer: authority)
        let sourceDigest = try previousLocation.digest(EnrollmentRelayLocation.self)
        guard source.account == account, successor.account == account, previous == sourceDigest, successor.previous == sourceDigest,
              (0..<9_007_199_254_740_991).contains(source.sequence), successor.sequence == source.sequence + 1,
              (source.sequence == 0) == (source.previous == account),
              EnrollmentRelayLocation.accepts(origin: source.relayOrigin, accountID: source.relayAccountId),
              successor.relayOrigin != source.relayOrigin || successor.relayAccountId != source.relayAccountId,
              (0...9_007_199_254_740_991).contains(knownMembership.sequence), knownMembership.sequence <= membershipSequence,
              CloudflareRelayFrame.isDigest(knownMembership.digest), (knownMembership.sequence == 0) == (knownMembership.digest == account),
              knownMembership.sequence != membershipSequence || knownMembership.digest == membershipHead,
              [source.previous, consentDigest, directoryReceiptDigest, fenceDigest, manifestDigest, preparedDigest,
               requestId, snapshotDigest].allSatisfy(CloudflareRelayFrame.isDigest) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
    }
}

struct AccountRelayRecoveryActivation: AccountEnrollmentStatement, Equatable {
    static let signingPurpose = "relay-move-recovery-activation"
    let activation: AccountRelayMoveActivation
    let inboxGeneration: String

    struct Receipt: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-recovery-activated"
        let account: String
        let activatedAt: Int64
        let activationDigest: String
        let commitDigest: String
        let destinationAccountId: String
        let destinationOrigin: String
        let directoryReceiptDigest: String
        let inboxGeneration: String
        let locationDigest: String
        let locationSequence: Int64
        let membershipHead: String
        let membershipSequence: Int64
        let snapshotDigest: String
    }

    func matches(commit: AccountRelayRecoveryCommit, commitDigest: String, location: EnrollmentRelayLocation) throws -> Bool {
        let locationDigest = try commit.location.digest(EnrollmentRelayLocation.self)
        return activation.account == commit.account && activation.commitDigest == commitDigest &&
            activation.inboxGeneration == nil &&
            activation.destinationAccountId == location.relayAccountId && activation.destinationOrigin == location.relayOrigin &&
            activation.directoryReceiptDigest == commit.directoryReceiptDigest && activation.snapshotDigest == commit.snapshotDigest &&
            activation.membershipHead == commit.membershipHead && activation.membershipSequence == commit.membershipSequence &&
            inboxGeneration == commit.inboxGeneration && activation.locationDigest == locationDigest
    }

    static func verify(_ signed: SignedAccountEnrollment, receipt: SignedAccountEnrollment, ordered: AccountRelayRecoveryCommit,
                       commitDigest: String, location: EnrollmentRelayLocation, destination: CloudflareRelayClient.MoveSigningIdentity,
                       authority: EnrollmentSigningIdentity) throws {
        let settled = try signed.verify(Self.self, signer: authority)
        let mounted = try receipt.verify(Receipt.self, signer: destination.signingKey)
        let locationDigest = try ordered.location.digest(EnrollmentRelayLocation.self)
        guard location.relayOrigin == destination.origin,
              try settled.matches(commit: ordered, commitDigest: commitDigest, location: location),
              try mounted.activationDigest == signed.digest(Self.self),
              mounted.account == ordered.account, mounted.commitDigest == commitDigest,
              mounted.destinationAccountId == location.relayAccountId, mounted.destinationOrigin == location.relayOrigin,
              mounted.directoryReceiptDigest == ordered.directoryReceiptDigest, mounted.snapshotDigest == ordered.snapshotDigest,
              mounted.inboxGeneration == ordered.inboxGeneration, mounted.locationDigest == locationDigest,
              mounted.locationSequence == location.sequence, mounted.membershipHead == ordered.membershipHead,
              mounted.membershipSequence == ordered.membershipSequence, mounted.activatedAt > 0,
              mounted.activatedAt < settled.activation.expiresAt else {
            throw AccountEnrollmentError.invalidArtifact
        }
    }
}

/// Authority-checked recovery evidence and the destination-encrypted inner sections.
public struct AccountRelayRecoveryTransfer: Sendable {
    public let manifest: AccountRelayRecoveryManifest
    public let consent: SignedAccountEnrollment
    public let fence: SignedAccountEnrollment
    public let stop: SignedAccountEnrollment
    public let ticket: SignedAccountEnrollment
    public let sealedSections: [AccountRelayMoveSealer.Section: Data]

    func verifyPrepared(_ signed: SignedAccountEnrollment, ticket offer: AccountRelayMoveTicket) throws {
        let receipt = try signed.verify(AccountRelayRecoveryPrepared.self, signer: offer.signingKey)
        let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
        let manifestDigest = try manifest.validatedDigest()
        guard let directory = manifest.artifacts.first(where: { $0.kind == "directory" }),
              manifest.account == offer.account, manifest.ticketDigest == ticketDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let expected = try AccountRelayRecoveryPrepared(account: offer.account,
            consentDigest: consent.digest(AccountRelayRecoveryConsent.self), destinationAccountId: offer.destinationAccountId,
            destinationOrigin: offer.destinationOrigin, directoryReceiptDigest: directory.provenanceDigest, expiresAt: offer.expiresAt,
            fenceDigest: fence.digest(AccountRelayRecoveryWriteFence.self), inboxGeneration: manifest.inboxGeneration,
            manifestDigest: manifestDigest, membershipHead: manifest.membershipCheckpoint.digest,
            membershipSequence: manifest.membershipCheckpoint.sequence, previous: offer.previous, requestId: offer.requestId,
            snapshotDigest: manifest.installationSnapshotDigest(), ticketDigest: ticketDigest)
        guard receipt == expected else { throw RemoteError.invalidResponse }
    }

    private struct Context: Encodable {
        let consentDigest: String
        let fenceDigest: String
        let manifestDigest: String
        let section: String
        let ticketDigest: String
    }

    #if os(macOS)
    static func seal(_ prepared: PreparedRelayRecoveryManifest, consent: SignedAccountEnrollment,
                     fence: SignedAccountEnrollment, stop: SignedAccountEnrollment, ticket: SignedAccountEnrollment,
                     verifiedManifestDigest: String) throws -> Self {
        let manifest = prepared.manifest
        let offer = try ticket.read(AccountRelayMoveTicket.self)
        let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
        let consentStatement = try consent.read(AccountRelayRecoveryConsent.self)
        let fenceStatement = try fence.read(AccountRelayRecoveryWriteFence.self)
        let fenceDigest = try fence.digest(AccountRelayRecoveryWriteFence.self)
        guard try manifest.validatedDigest() == verifiedManifestDigest,
              try stop.digest(RelayWriteLeaseStop.self) == fenceStatement.stopDigest,
              consentStatement.manifestDigest == verifiedManifestDigest,
              consentStatement.acceptsPossibleLossOfNewerUpdates, consentStatement.fenceDigest == fenceDigest,
              manifest.ticketDigest == ticketDigest, consentStatement.ticketDigest == ticketDigest,
              manifest.account == offer.account, offer.transferSuite == "HPKE-P256-HKDF-SHA256-AES-256-GCM",
              Double(offer.expiresAt) > Date.now.timeIntervalSince1970 * 1_000,
              let key = Data(base64URL: offer.transferKey), key.count == 65, key.base64URL == offer.transferKey,
              Set(prepared.sections.keys.map(\.rawValue)) == Set(manifest.artifacts.map(\.kind)) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let recipient = try P256.KeyAgreement.PublicKey(x963Representation: key)
        let consentDigest = try consent.digest(AccountRelayRecoveryConsent.self)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var sealed: [AccountRelayMoveSealer.Section: Data] = [:]
        var chunkCount = 0
        let chunkSize = 48 * 1_024
        for asset in manifest.artifacts {
            guard let section = AccountRelayMoveSealer.Section(rawValue: asset.kind),
                  let bytes = prepared.sections[section], asset.matches(bytes) else {
                throw AccountEnrollmentError.invalidArtifact
            }
            let context = Context(consentDigest: consentDigest, fenceDigest: fenceDigest,
                manifestDigest: verifiedManifestDigest, section: section.rawValue, ticketDigest: ticketDigest)
            let aad = try Data("myterm-account-v1:relay-move-recovery-section-aad\u{0}".utf8) + encoder.encode(context)
            let frame = try AccountRelayMoveSealer.sealFrame(bytes, recipientKey: recipient, aad: aad,
                info: Data("myterm-account-v1:relay-move-recovery-section-hpke\u{0}".utf8))
            chunkCount += (frame.count + chunkSize - 1) / chunkSize
            guard chunkCount <= 128 else { throw RemoteError.messageTooLarge }
            sealed[section] = frame
        }
        guard Double(offer.expiresAt) > Date.now.timeIntervalSince1970 * 1_000 else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return Self(manifest: manifest, consent: consent, fence: fence, stop: stop, ticket: ticket, sealedSections: sealed)
    }
    #endif
}

extension AccountRelayRecoveryManifest {
    var inboxGeneration: String {
        Self.inboxGeneration(for: ticketDigest)
    }

    static func inboxGeneration(for ticketDigest: String) -> String {
        digest(Data("myterm-account-v1:relay-move-recovery-inbox-generation\u{0}\(ticketDigest)".utf8))
    }

    var installationSections: [AccountRelayMoveSealer.Transfer.SectionDigest] {
        var digests = artifacts.map {
            AccountRelayMoveSealer.Transfer.SectionDigest(kind: $0.kind, plaintextDigest: $0.digest)
        }
        let emptyRecords = Self.digest(Data(#"{"records":[],"version":1}"#.utf8))
        digests.append(.init(kind: "inboxAcknowledgements", plaintextDigest: emptyRecords))
        digests.append(.init(kind: "pendingOperations", plaintextDigest: emptyRecords))
        if omittedSections.contains("currentState") {
            let emptyState = Self.digest(Data(#"{"record":null,"version":1}"#.utf8))
            digests.append(.init(kind: "currentState", plaintextDigest: emptyState))
        }
        return digests.sorted { $0.kind < $1.kind }
    }

    func installationSnapshotDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let snapshot = try encoder.encode(installationSections)
        return Self.digest(Data("myterm-account-v1:relay-move-installation-sections\u{0}".utf8) + snapshot)
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}
