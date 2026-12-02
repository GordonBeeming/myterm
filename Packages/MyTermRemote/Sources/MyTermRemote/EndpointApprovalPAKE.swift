import CMyTermApproval
import CryptoKit
import Foundation

/// The public claims that both endpoints must agree on before opening their pinned TLS channel.
public struct EndpointApprovalBinding: Codable, Equatable, Sendable {
    public enum ApproverRole: String, Codable, Sendable { case client, server }

    public let accountAnchor: String
    public let relayOrigin: String
    public let relayAccountID: String
    public let rendezvousID: String
    public let applicant: EnrollmentSigningIdentity
    public let approver: EnrollmentSigningIdentity
    public let approverRole: ApproverRole
    public let applicantAgreementKey: String
    public let approverAgreementKey: String
    private let role: String

    private enum CodingKeys: String, CodingKey {
        case accountAnchor = "account_anchor"
        case relayOrigin = "relay_origin"
        case relayAccountID = "relay_account_id"
        case rendezvousID = "request"
        case applicant = "new_public_key"
        case approver = "approver_public_key"
        case approverRole = "approver_role"
        case applicantAgreementKey = "new_agreement_key"
        case approverAgreementKey = "approver_agreement_key"
        case role
    }

    public init(
        accountAnchor: String, relay: RelayEndpoint, relayAccountID: UUID, rendezvousID: String,
        applicant: EnrollmentSigningIdentity, approver: EnrollmentSigningIdentity, approverRole: ApproverRole,
        applicantAgreementKey: P256.KeyAgreement.PublicKey, approverAgreementKey: P256.KeyAgreement.PublicKey
    ) throws {
        self.accountAnchor = accountAnchor
        relayOrigin = relay.canonicalOrigin
        self.relayAccountID = relayAccountID.uuidString.lowercased()
        self.rendezvousID = rendezvousID
        self.applicant = applicant
        self.approver = approver
        self.approverRole = approverRole
        self.applicantAgreementKey = applicantAgreementKey.x963Representation.base64URL
        self.approverAgreementKey = approverAgreementKey.x963Representation.base64URL
        role = "client"
        try validate()
    }

    public func canonicalBytes() throws -> Data {
        try validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    private func validate() throws {
        guard role == "client", CloudflareRelayFrame.isDigest(accountAnchor), applicant != approver,
              applicantAgreementKey != approverAgreementKey,
              let relayURL = URL(string: relayOrigin), try RelayEndpoint(relayURL).canonicalOrigin == relayOrigin,
              let accountID = UUID(uuidString: relayAccountID), accountID.uuidString.lowercased() == relayAccountID,
              accountID.uuid.6 & 0xf0 == 0x40, accountID.uuid.8 & 0xc0 == 0x80,
              let request = Data(base64URL: rendezvousID), request.count == 32, request.base64URL == rendezvousID else {
            throw RemoteError.invalidMessage
        }
        for encodedKey in [applicantAgreementKey, approverAgreementKey] {
            guard let key = Data(base64URL: encodedKey), key.count == 65, key.base64URL == encodedKey else {
                throw RemoteError.invalidMessage
            }
            _ = try P256.KeyAgreement.PublicKey(x963Representation: key)
        }
    }
}

/// A one-exchange PAKE context. Finish and verify each consume their respective input exactly once.
public final class ConfirmedEndpointApproval {
    public let binding: EndpointApprovalBinding
    private let role: EndpointApprovalPAKE.Role
    private var opened = false

    fileprivate init(binding: EndpointApprovalBinding, role: EndpointApprovalPAKE.Role) {
        self.binding = binding
        self.role = role
    }

    public func openTLS(identity: Curve25519.Signing.PrivateKey) throws -> EndpointApprovalTLS {
        guard !opened else { throw RemoteError.replayedMessage }
        opened = true
        return try EndpointApprovalTLS(binding: binding, role: role, identity: identity)
    }
}

final class EndpointApprovalPAKE {
    enum Role: Equatable { case applicant, approver }

    private let context: OpaquePointer
    private let binding: EndpointApprovalBinding
    private let role: Role
    let message: Data

    init(role: Role, code: EndpointApprovalCode, binding: EndpointApprovalBinding) throws {
        self.binding = binding
        self.role = role
        let canonical = try binding.canonicalBytes()
        var digits = Data(code.digits.utf8)
        defer { digits.resetBytes(in: digits.startIndex..<digits.endIndex) }
        var message = Data(count: Int(MT_APPROVAL_MESSAGE_BYTES))
        let started = digits.withUnsafeBytes { digitBytes in
            canonical.withUnsafeBytes { bindingBytes in
                message.withUnsafeMutableBytes { output in
                    mt_approval_start(Int32(role == .applicant ? MT_APPROVAL_APPLICANT : MT_APPROVAL_APPROVER),
                        digitBytes.bindMemory(to: UInt8.self).baseAddress, digitBytes.count,
                        bindingBytes.bindMemory(to: UInt8.self).baseAddress, bindingBytes.count,
                        output.bindMemory(to: UInt8.self).baseAddress)
                }
            }
        }
        guard let started else { throw RemoteError.invalidMessage }
        context = started
        self.message = message
    }

    deinit { mt_approval_free(context) }

    func confirmation(for peerMessage: Data) throws -> Data {
        var confirmation = Data(count: Int(MT_APPROVAL_CONFIRMATION_BYTES))
        let result = peerMessage.withUnsafeBytes { peer in
            confirmation.withUnsafeMutableBytes { output in
                mt_approval_finish(context, peer.bindMemory(to: UInt8.self).baseAddress, peer.count,
                                   output.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        guard result == 1 else { throw RemoteError.invalidMessage }
        return confirmation
    }

    func verifyPeer(_ confirmation: Data) throws -> ConfirmedEndpointApproval {
        let result = confirmation.withUnsafeBytes { peer in
            mt_approval_verify(context, peer.bindMemory(to: UInt8.self).baseAddress, peer.count)
        }
        guard result == 1 else { throw RemoteError.wrongPeer }
        return ConfirmedEndpointApproval(binding: binding, role: role)
    }
}
