import CryptoKit
import Foundation

/// A content manifest for an unavailable-source transfer.
public struct AccountRelayRecoveryManifest: AccountEnrollmentStatement {
    public static let signingPurpose = "relay-move-recovery-manifest"

    public struct Artifact: Codable, Equatable, Sendable {
        public let byteCount: Int
        public let digest: String
        public let formatVersion: Int
        public let kind: String
        public let provenanceDigest: String

        /// Pass the exact inner bytes and the digest of their verification evidence.
        public init(section: AccountRelayMoveSealer.Section, bytes: Data, provenanceDigest: String) throws {
            guard (1...6 * 1_024 * 1_024).contains(bytes.count),
                  CloudflareRelayFrame.isDigest(provenanceDigest) else { throw AccountEnrollmentError.invalidArtifact }
            byteCount = bytes.count
            digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            formatVersion = 1
            kind = section.rawValue
            self.provenanceDigest = provenanceDigest
        }

        public func matches(_ bytes: Data) -> Bool {
            guard bytes.count == byteCount else { return false }
            return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == digest
        }
    }

    public let account: String
    public let artifacts: [Artifact]
    public let membershipCheckpoint: EnrollmentMembershipCheckpoint
    public let omittedSections: [String]
    public let ticketDigest: String

    public init(account: String, ticketDigest: String, membershipCheckpoint: EnrollmentMembershipCheckpoint,
                artifacts: [Artifact]) throws {
        self.account = account
        self.ticketDigest = ticketDigest
        self.membershipCheckpoint = membershipCheckpoint
        self.artifacts = artifacts.sorted { $0.kind < $1.kind }
        omittedSections = Self.omissions(for: artifacts)
        try validate()
    }

    private static func omissions(for artifacts: [Artifact]) -> [String] {
        Set(AccountRelayMoveSealer.Section.allCases.map(\.rawValue))
            .subtracting(artifacts.map(\.kind)).sorted()
    }

    func validatedDigest() throws -> String {
        try validate()
        return try SignedAccountEnrollment.digest(of: self)
    }

    private func validate() throws {
        let required: Set<String> = ["directory", "enrollmentAllocations", "membership", "relayConfiguration"]
        let included = artifacts.map(\.kind)
        guard CloudflareRelayFrame.isDigest(account), CloudflareRelayFrame.isDigest(ticketDigest),
              CloudflareRelayFrame.isDigest(membershipCheckpoint.digest),
              (0...9_007_199_254_740_990).contains(membershipCheckpoint.sequence),
              (membershipCheckpoint.sequence == 0) == (membershipCheckpoint.digest == account),
              included == Array(Set(included)).sorted(), required.isSubset(of: included),
              Set(included).isSubset(of: required.union(["currentState"])),
              omittedSections == Self.omissions(for: artifacts),
              artifacts.allSatisfy({ artifact in
                  (1...6 * 1_024 * 1_024).contains(artifact.byteCount) && artifact.formatVersion == 1 &&
                      CloudflareRelayFrame.isDigest(artifact.digest) && CloudflareRelayFrame.isDigest(artifact.provenanceDigest)
              }) else { throw AccountEnrollmentError.invalidArtifact }
    }
}

public struct AccountRelayRecoveryConsent: AccountEnrollmentStatement, Equatable {
    public static let signingPurpose = "relay-move-recovery-consent"
    let acceptsPossibleLossOfNewerUpdates: Bool
    let account: String
    let actor: EnrollmentSigningIdentity
    let fenceDigest: String
    let manifestDigest: String
    let membershipHead: String
    let membershipSequence: Int64
    let ticketDigest: String

    /// Sign only after the user accepts possible loss for this exact manifest.
    public static func sign(manifest: AccountRelayRecoveryManifest, verifiedFenceDigest: String,
                            acceptsPossibleLossOfNewerUpdates: Bool,
                            signer: Curve25519.Signing.PrivateKey) throws -> SignedAccountEnrollment {
        guard acceptsPossibleLossOfNewerUpdates else { throw AccountEnrollmentError.invalidArtifact }
        let consent = try expected(manifest: manifest, fenceDigest: verifiedFenceDigest,
                                   actor: EnrollmentSigningIdentity(signer.publicKey))
        return try SignedAccountEnrollment(consent, signer: signer)
    }

    /// The caller supplies the currently approved actor and independently verified authority fence.
    public static func verify(_ signed: SignedAccountEnrollment, manifest: AccountRelayRecoveryManifest,
                              verifiedFenceDigest: String, approvedActor: EnrollmentSigningIdentity) throws {
        let consent = try signed.verify(Self.self, signer: approvedActor)
        guard try consent == expected(manifest: manifest, fenceDigest: verifiedFenceDigest, actor: approvedActor) else {
            throw AccountEnrollmentError.invalidArtifact
        }
    }

    private static func expected(manifest: AccountRelayRecoveryManifest, fenceDigest: String,
                                 actor: EnrollmentSigningIdentity) throws -> Self {
        guard CloudflareRelayFrame.isDigest(fenceDigest) else { throw AccountEnrollmentError.invalidArtifact }
        return Self(acceptsPossibleLossOfNewerUpdates: true, account: manifest.account, actor: actor,
                    fenceDigest: fenceDigest, manifestDigest: try manifest.validatedDigest(),
                    membershipHead: manifest.membershipCheckpoint.digest,
                    membershipSequence: manifest.membershipCheckpoint.sequence, ticketDigest: manifest.ticketDigest)
    }
}
