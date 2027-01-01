import CMyTermApproval
import CryptoKit
import Foundation

/// TLS 1.3 with both identity keys pinned by the completed approval exchange.
public final class EndpointApprovalTLS {
    public struct Step {
        public let outgoing: Data
        public let plaintext: Data
        public let authenticated: Bool
        public let peerClosed: Bool
    }

    public struct ApplicantStep {
        public let outgoing: Data
        public let applicant: VerifiedApprovalApplicant?
    }

    public struct VerifiedApprovalApplicant: Sendable {
        fileprivate let binding: EndpointApprovalBinding
        fileprivate let packet: ApplicantPacket

        #if os(macOS)
        public func register(in authority: LocalEnrollmentAuthorityClient,
                             identity: Curve25519.Signing.PrivateKey) async throws -> PendingApprovalApplicant {
            guard EnrollmentSigningIdentity(identity.publicKey) == binding.approver else { throw RemoteError.wrongPeer }
            let digest = SHA256.hash(data: try binding.canonicalBytes())
            let value = Array(digest.prefix(16))
            let operation = UUID(uuid: (value[0], value[1], value[2], value[3], value[4], value[5], value[6], value[7],
                                        value[8], value[9], value[10], value[11], value[12], value[13], value[14], value[15]))
            let request = ManageServerEnrollment(account: binding.accountAnchor, operation: operation, actor: binding.approver,
                                                  change: .approveClient(packet.approval))
            let admission = try await authority.manage(SignedAccountEnrollment(request, signer: identity))
            let challenge = try await authority.beginDirectoryKeyPossession(packet.directoryRegistration)
            return PendingApprovalApplicant(binding: binding, admission: admission, challenge: challenge)
        }
        #endif
    }

    public struct PendingApprovalApplicant: Sendable {
        fileprivate let binding: EndpointApprovalBinding
        fileprivate let admission: SignedAccountEnrollment
        public let challenge: SignedAccountEnrollment

        #if os(macOS)
        public func completeDirectoryRegistration(_ response: SignedAccountEnrollment,
                                                  in authority: LocalEnrollmentAuthorityClient) async throws -> RegisteredApprovalApplicant {
            let expected = try challenge.read(DirectoryKeyChallenge.self)
            let request = try response.verify(ManageServerEnrollment.self, signer: binding.applicant)
            guard request.account == binding.accountAnchor, request.actor == binding.applicant,
                  request.operation == expected.operation,
                  case .proveDirectoryKey(let proof) = request.change,
                  proof.challengeId == expected.challengeId,
                  proof.registration.endpoint == binding.applicant,
                  proof.registration.agreementKey == binding.applicantAgreementKey else { throw RemoteError.wrongPeer }
            let registration = try await authority.manage(response)
            return RegisteredApprovalApplicant(binding: binding, receipts: [admission, registration])
        }
        #endif
    }

    public struct RegisteredApprovalApplicant: Sendable {
        fileprivate let binding: EndpointApprovalBinding
        public let receipts: [SignedAccountEnrollment]

        #if os(macOS)
        public func authorizeRouting(_ signed: SignedAccountEnrollment, in authority: LocalEnrollmentAuthorityClient,
                                     accountBinding: EnrollmentAccountBinding) async throws -> SignedAccountEnrollment {
            let orderingKey = try accountBinding.verifiedAuthority(pinnedAnchor: binding.accountAnchor)
            let request = try signed.verify(EnrollmentRoutingRequest.self, signer: binding.applicant)
            guard request.endpoint == binding.applicant, request.account == binding.accountAnchor,
                  request.relayAccountId == binding.relayAccountID, request.relayOrigin == binding.relayOrigin else {
                throw RemoteError.wrongPeer
            }
            let signedGrant = try await authority.authorizeRelayRouting(signed)
            let grant = try signedGrant.verify(EnrollmentRoutingAuthorization.self, signer: orderingKey)
            guard grant.role == "client", grant.request == request else { throw RemoteError.wrongPeer }
            return signedGrant
        }
        #endif
    }

    fileprivate struct ApplicantPacket: Codable, Sendable {
        let approval: SignedAccountEnrollment
        let directoryRegistration: SignedAccountEnrollment
        /// What the person calls the device, for the account's list of them. Left out when there is
        /// none, so that the packet is the one an earlier receiver knows.
        let deviceName: String?
    }

    private static let maximumApplicantPacket = 8 * 1024

    private let context: OpaquePointer
    private let role: EndpointApprovalPAKE.Role
    public let binding: EndpointApprovalBinding
    private var applicantPacket = Data()
    private var applicantFinished = false
    private var directoryRequest: DirectoryKeyPossessionRequest?

    init(binding: EndpointApprovalBinding, role: EndpointApprovalPAKE.Role,
         identity: Curve25519.Signing.PrivateKey) throws {
        let applicant = role == .applicant
        let expected = applicant ? binding.applicant : binding.approver
        guard EnrollmentSigningIdentity(identity.publicKey) == expected else { throw RemoteError.wrongPeer }
        let peer = try (applicant ? binding.approver : binding.applicant).publicKey().rawRepresentation
        // The platform can expose the identity's seed through shared Data storage.
        var seed = Data(identity.rawRepresentation.map { $0 })
        defer { seed.resetBytes(in: seed.startIndex..<seed.endIndex) }
        let opened = seed.withUnsafeBytes { seedBytes in
            peer.withUnsafeBytes { keyBytes in
                mt_approval_tls_new(Int32(applicant ? MT_APPROVAL_APPLICANT : MT_APPROVAL_APPROVER),
                    seedBytes.bindMemory(to: UInt8.self).baseAddress, seedBytes.count,
                    keyBytes.bindMemory(to: UInt8.self).baseAddress, keyBytes.count)
            }
        }
        guard let opened else { throw RemoteError.invalidMessage }
        self.context = opened
        self.role = role
        self.binding = binding
    }

    deinit { mt_approval_tls_free(context) }

    public func pump(_ incoming: Data = Data()) throws -> Step {
        var outgoing = Data(count: Int(MT_APPROVAL_TLS_MAX_CIPHERTEXT))
        var plaintext = Data(count: Int(MT_APPROVAL_TLS_MAX_PLAINTEXT))
        var outgoingLength = 0
        var plaintextLength = 0
        let result = incoming.withUnsafeBytes { input in
            outgoing.withUnsafeMutableBytes { cipher in
                plaintext.withUnsafeMutableBytes { clear in
                    mt_approval_tls_pump(context, input.bindMemory(to: UInt8.self).baseAddress, input.count,
                        cipher.bindMemory(to: UInt8.self).baseAddress, cipher.count, &outgoingLength,
                        clear.bindMemory(to: UInt8.self).baseAddress, clear.count, &plaintextLength)
                }
            }
        }
        guard result == 1 else { throw RemoteError.wrongPeer }
        outgoing.removeSubrange(outgoingLength..<outgoing.count)
        plaintext.removeSubrange(plaintextLength..<plaintext.count)
        return Step(outgoing: outgoing, plaintext: plaintext,
                    authenticated: mt_approval_tls_open(context) == 1,
                    peerClosed: mt_approval_tls_peer_closed(context) == 1)
    }

    public func send(_ plaintext: Data) throws {
        let result = plaintext.withUnsafeBytes { input in
            mt_approval_tls_send(context, input.bindMemory(to: UInt8.self).baseAddress, input.count)
        }
        guard result == 1 else { throw RemoteError.invalidMessage }
    }

    public func close() throws {
        guard mt_approval_tls_close(context) == 1 else { throw RemoteError.disconnected }
    }

    public func sendApplicantRegistration(expiresAt: Date, identity: Curve25519.Signing.PrivateKey,
                                          agreement: P256.KeyAgreement.PrivateKey,
                                          deviceName: String? = nil) throws {
        let now = Date().timeIntervalSince1970
        let expiry = expiresAt.timeIntervalSince1970
        guard role == .applicant, !applicantFinished,
              EnrollmentSigningIdentity(identity.publicKey) == binding.applicant,
              agreement.publicKey.x963Representation.base64URL == binding.applicantAgreementKey,
              expiry > now, expiry - now <= 300 else { throw RemoteError.wrongPeer }
        let proof = try ClientApprovalProof(account: binding.accountAnchor, applicant: binding.applicant,
            approver: binding.approver, transcriptDigest: transcriptDigest(), expiresAt: Int64(expiry))
        let registration = try DirectoryKeyPossessionRequest(account: binding.accountAnchor, identity: identity, agreement: agreement)
        let packet = try ApplicantPacket(approval: SignedAccountEnrollment(proof, signer: identity),
                                         directoryRegistration: registration.proposal,
                                         deviceName: deviceName)
        let body = try JSONEncoder().encode(packet)
        guard body.count <= Self.maximumApplicantPacket else { throw RemoteError.messageTooLarge }
        var length = UInt32(body.count).bigEndian
        var record = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        record.append(body)
        try send(record)
        directoryRequest = registration
        applicantFinished = true
    }

    func answerDirectoryChallenge(_ challenge: SignedAccountEnrollment, accountBinding: EnrollmentAccountBinding,
                                  identity: Curve25519.Signing.PrivateKey, agreement: P256.KeyAgreement.PrivateKey) throws
        -> SignedAccountEnrollment {
        guard role == .applicant, mt_approval_tls_open(context) == 1, let directoryRequest else {
            throw RemoteError.authenticationRequired
        }
        return try directoryRequest.response(to: challenge, accountBinding: accountBinding,
                                              role: .client, identity: identity, agreement: agreement)
    }

    public func receiveApplicant(_ incoming: Data) throws -> ApplicantStep {
        guard role == .approver, !applicantFinished else { throw RemoteError.replayedMessage }
        let step = try pump(incoming)
        guard applicantPacket.count + step.plaintext.count <= Self.maximumApplicantPacket + 4 else {
            applicantFinished = true
            throw RemoteError.messageTooLarge
        }
        applicantPacket.append(step.plaintext)
        let verified = try verifyApplicantPacket(peerClosed: step.peerClosed)
        return ApplicantStep(outgoing: step.outgoing, applicant: verified)
    }

    private func verifyApplicantPacket(peerClosed: Bool) throws -> VerifiedApprovalApplicant? {
        if applicantPacket.count < 4 {
            if peerClosed { throw RemoteError.invalidMessage }
            return nil
        }
        let length = applicantPacket.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...Self.maximumApplicantPacket).contains(length), applicantPacket.count <= length + 4 else {
            applicantFinished = true
            throw RemoteError.invalidMessage
        }
        if applicantPacket.count < length + 4 {
            if peerClosed { throw RemoteError.invalidMessage }
            return nil
        }
        applicantFinished = true
        let packet = try JSONDecoder().decode(ApplicantPacket.self, from: applicantPacket.dropFirst(4))
        let proof = try packet.approval.verify(ClientApprovalProof.self, signer: binding.applicant)
        let request = try packet.directoryRegistration.verify(ManageServerEnrollment.self, signer: binding.applicant)
        guard proof.account == binding.accountAnchor, proof.applicant == binding.applicant, proof.approver == binding.approver,
              try proof.transcriptDigest == transcriptDigest(), request.account == proof.account, request.actor == proof.applicant,
              case .registerDirectoryKey(let key) = request.change, key.endpoint == proof.applicant,
              key.agreementKey == binding.applicantAgreementKey else { throw RemoteError.wrongPeer }
        return VerifiedApprovalApplicant(binding: binding, packet: packet)
    }

    private func transcriptDigest() throws -> String {
        SHA256.hash(data: try binding.canonicalBytes()).map { String(format: "%02x", $0) }.joined()
    }
}
