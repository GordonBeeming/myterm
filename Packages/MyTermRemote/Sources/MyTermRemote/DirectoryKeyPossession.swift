import CryptoKit
import Foundation

public struct DirectoryKeyProof: Codable, Sendable, Equatable {
    let registration: DirectoryAgreementRegistration
    let challengeId: String
    let response: String
}

public enum DirectoryKeyRole: String, Codable, Sendable { case client, server }

struct DirectoryKeyChallenge: AccountEnrollmentStatement {
    static let signingPurpose = "directory-key-possession-challenge"
    let account: String
    let endpoint: EnrollmentSigningIdentity
    let role: DirectoryKeyRole
    let operation: String
    let agreementKey: String
    let challengeId: String
    let expiresAt: Int64
    let encapsulatedKey: String
    let ciphertext: String
}

struct DirectoryKeyPossessionRequest: Sendable {
    let proposal: SignedAccountEnrollment
    private let account: String
    private let registration: DirectoryAgreementRegistration
    private let operation: UUID

    init(account: String, identity: Curve25519.Signing.PrivateKey, agreement: P256.KeyAgreement.PrivateKey,
         operation: UUID = UUID()) throws {
        let endpoint = EnrollmentSigningIdentity(identity.publicKey)
        let registration = DirectoryAgreementRegistration(endpoint: endpoint, key: agreement.publicKey)
        self.account = account
        self.operation = operation
        self.registration = registration
        proposal = try SignedAccountEnrollment(ManageServerEnrollment(account: account, operation: operation,
            actor: endpoint, change: .registerDirectoryKey(registration)), signer: identity)
    }

    func response(to signed: SignedAccountEnrollment, accountBinding: EnrollmentAccountBinding,
                  role: DirectoryKeyRole, identity: Curve25519.Signing.PrivateKey,
                  agreement: P256.KeyAgreement.PrivateKey) throws -> SignedAccountEnrollment {
        let authority = try accountBinding.verifiedAuthority(pinnedAnchor: account)
        let challenge = try signed.verify(DirectoryKeyChallenge.self, signer: authority)
        let now = Int64(Date().timeIntervalSince1970)
        let endpoint = EnrollmentSigningIdentity(identity.publicKey)
        guard challenge.account == account, challenge.endpoint == endpoint, endpoint == registration.endpoint,
              challenge.role == role, challenge.operation == operation.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
              challenge.agreementKey == registration.agreementKey,
              registration.agreementKey == agreement.publicKey.x963Representation.base64URL,
              challenge.expiresAt > now, challenge.expiresAt - now <= 120,
              let challengeID = Data(base64URL: challenge.challengeId), challengeID.count == 32,
              challengeID.base64URL == challenge.challengeId,
              let encapsulated = Data(base64URL: challenge.encapsulatedKey), encapsulated.count == 65,
              encapsulated.base64URL == challenge.encapsulatedKey,
              let ciphertext = Data(base64URL: challenge.ciphertext), ciphertext.count == 48,
              ciphertext.base64URL == challenge.ciphertext else { throw AccountEnrollmentError.invalidArtifact }
        let aad = try [account, endpoint.id, role.rawValue, challenge.operation, challenge.agreementKey,
                       challenge.challengeId, String(challenge.expiresAt)].joined(separator: "\n")
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: .P256_SHA256_AES_GCM_256,
            info: Data("myterm-directory-key-possession-v1".utf8), encapsulatedKey: encapsulated)
        var nonce = try recipient.open(ciphertext, authenticating: Data(aad.utf8))
        defer { nonce.resetBytes(in: nonce.startIndex..<nonce.endIndex) }
        guard nonce.count == 32 else { throw AccountEnrollmentError.invalidArtifact }
        let proof = DirectoryKeyProof(registration: registration, challengeId: challenge.challengeId, response: nonce.base64URL)
        return try SignedAccountEnrollment(ManageServerEnrollment(account: account, operation: operation,
            actor: endpoint, change: .proveDirectoryKey(proof)), signer: identity)
    }
}
