import CryptoKit
import Foundation

public struct CloudflareRelayAccount: Equatable, Sendable {
    public let id: UUID
    public let anchor: String

    public init(id: UUID, anchor: String) throws {
        guard CloudflareRelayFrame.isDigest(anchor) else { throw RemoteError.invalidMessage }
        self.id = id
        self.anchor = anchor
    }

    fileprivate var path: String { "v1/accounts/\(id.uuidString.lowercased())" }
}

public struct CloudflareRelayEndpointKey: Sendable {
    public enum Purpose: String, Sendable {
        case genesis, admit, revoke, connect, liveness
        case canonicalRouteAdmit = "canonical-route-admit"
        case canonicalRouteRemovals = "canonical-route-removals"
        case relaySetting = "relay-setting"
        case writeLeaseAdopt = "write-lease-adopt"
        case writeLeaseAdoptionOptions = "write-lease-adoption-options"
        case writeLeaseOffer = "write-lease-offer"
        case writeLeaseInstall = "write-lease-install"
        case approvalApplicant = "approval-applicant"
        case approvalApprover = "approval-approver"
        case stateRead = "state-read"
        case stateWrite = "state-write"
        case inboxEnqueue = "inbox-enqueue"
        case inboxList = "inbox-list"
        case inboxAck = "inbox-ack"
        case moveSourceStorage = "move-source-storage"
        case moveSourceManifest = "move-source-manifest"
        case moveForwardingRead = "move-forwarding-read"
        case moveForwardingWrite = "move-forwarding-write"
    }

    private let key: Curve25519.Signing.PrivateKey

    public init() { key = Curve25519.Signing.PrivateKey() }

    public init(rawRepresentation: Data) throws {
        key = try Curve25519.Signing.PrivateKey(rawRepresentation: rawRepresentation)
    }

    public var rawRepresentation: Data { key.rawRepresentation }
    public var publicKey: Data { key.publicKey.rawRepresentation }
    public var endpointID: String { CloudflareRelayFrame.hex(SHA256.hash(data: publicKey)) }

    public func proof(for relay: RelayEndpoint, anchor: String, purpose: Purpose,
                      nonce: String, body: Data = Data()) throws -> String {
        guard CloudflareRelayFrame.isDigest(anchor),
              let bytes = Data(base64URL: nonce), bytes.count == 32, bytes.base64URL == nonce,
              purpose != .liveness || body.isEmpty else {
            throw RemoteError.invalidMessage
        }
        let transcript = [
            "myterm-relay-endpoint-v1", relay.canonicalOrigin, anchor, endpointID,
            purpose.rawValue, nonce, CloudflareRelayFrame.hex(SHA256.hash(data: body)),
        ].joined(separator: "\n")
        return try key.signature(for: Data(transcript.utf8)).base64URL
    }
}

public enum CloudflareRelayFrame {
    private static let maximumCiphertextBytes = 65_536
    private static let endpointIDBytes = 32
    private static let receiptBytes = 16

    public struct Incoming: Equatable, Sendable {
        public let sender: String
        public let receipt: String
        public let ciphertext: Data
    }

    public static func outgoing(destination: String, ciphertext: Data) throws -> Data {
        guard isDigest(destination), !ciphertext.isEmpty else { throw RemoteError.invalidMessage }
        guard ciphertext.count <= maximumCiphertextBytes else { throw RemoteError.messageTooLarge }
        let digits = Array(destination)
        let destinationBytes = stride(from: 0, to: digits.count, by: 2).compactMap { offset in
            UInt8(String(digits[offset...offset + 1]), radix: 16)
        }
        guard destinationBytes.count == endpointIDBytes else { throw RemoteError.invalidMessage }
        return Data(destinationBytes) + ciphertext
    }

    public static func received(_ bytes: Data) throws -> Incoming {
        let prefixBytes = endpointIDBytes + receiptBytes
        guard bytes.count > prefixBytes else { throw RemoteError.invalidMessage }
        guard bytes.count - prefixBytes <= maximumCiphertextBytes else { throw RemoteError.messageTooLarge }
        return Incoming(sender: hex(bytes.prefix(endpointIDBytes)),
                        receipt: Data(bytes.dropFirst(endpointIDBytes).prefix(receiptBytes)).base64URL,
                        ciphertext: Data(bytes.dropFirst(prefixBytes)))
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    fileprivate static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

public struct CloudflareRelayClient: Sendable {
    public struct Session: Decodable, Sendable {
        public let accountId: UUID
        public let expiresAt: Int64
        fileprivate let session: String
        fileprivate var origin: RelayEndpoint? = nil

        private enum CodingKeys: String, CodingKey { case accountId, expiresAt, session }

        func isBound(to relay: RelayEndpoint) -> Bool { origin == relay }

        /// Lets this machine's own server join under this sign-in. It holds the bearer, so it goes
        /// only to that server, over its stdin.
        public func serverHandover() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            var line = try encoder.encode(["accountId": accountId.uuidString.lowercased(), "session": session])
            line.append(0x0A)
            return line
        }
    }

    public struct ConnectTicket: Decodable, Sendable {
        public let expiresAt: Int64
        let ticket: String
    }

    public struct MoveSigningIdentity: Decodable, Sendable {
        public let origin: String
        public let signingKey: EnrollmentSigningIdentity
    }

    public enum EndpointKind: String, Encodable, Sendable {
        case client, server
    }

    public let relay: RelayEndpoint
    private let session: URLSession

    public init(relay: RelayEndpoint, session: URLSession = .shared) {
        self.relay = relay
        self.session = session
    }

    public func supportsNativeRelay() async throws -> Bool {
        let capabilities: Capabilities
        do { capabilities = try await send("GET", path: "v1/capabilities") }
        catch RemoteError.server(status: 404) { return false }
        guard capabilities.protocol == 1, capabilities.schema >= 2,
              capabilities.features.contains("approved-endpoint-relay-v1"),
              capabilities.features.contains("native-passkey-pkce-v1"),
              capabilities.features.contains("frame-flow-control-v1") else {
            throw RemoteError.unsupportedVersion
        }
        return true
    }

    public func moveSigningIdentity() async throws -> MoveSigningIdentity {
        let identity: MoveSigningIdentity = try await send("GET", path: "v1/move-identity")
        guard identity.origin == relay.canonicalOrigin else { throw RemoteError.wrongPeer }
        return identity
    }

    public func supportsCanonicalRouting() async throws -> Bool {
        let capabilities: Capabilities = try await send("GET", path: "v1/capabilities")
        return capabilities.protocol == 1 && capabilities.features.contains("canonical-relay-routes-v1")
    }

    public func exchange(attempt: SignInAttempt, callback: URL) async throws -> Session {
        guard attempt.relay == relay else { throw RemoteError.invalidEndpoint }
        let code = try attempt.authorizationCode(from: callback)
        let request = SessionRequest(code: code, codeVerifier: attempt.verifier,
                                     redirectUri: attempt.redirectURI.absoluteString)
        var reply: Session = try await post("v1/passkeys/session", json(request))
        guard Self.validCredential(reply.session), Self.isFuture(reply.expiresAt) else {
            throw RemoteError.invalidResponse
        }
        reply.origin = relay
        return reply
    }

    public func establish(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                          signedIn session: Session) async throws {
        guard account.id == session.accountId, Self.isFuture(session.expiresAt) else {
            throw RemoteError.authenticationRequired
        }
        let body = GenesisRequest(endpointId: key.endpointID, anchor: account.anchor,
                                  signingKey: key.publicKey.base64URL)
        let reply: GenesisReply = try await act(.genesis, account: account, key: key, body: json(body),
                                               bearer: session.session)
        guard reply.anchor == account.anchor, reply.endpointId == key.endpointID else {
            throw RemoteError.invalidResponse
        }
    }

    public func admit(account: CloudflareRelayAccount, approvingKey: CloudflareRelayEndpointKey,
                      endpointPublicKey: Data, kind: EndpointKind, relayEnabled: Bool) async throws -> String {
        guard endpointPublicKey.count == 32, kind == .server || relayEnabled else {
            throw RemoteError.invalidMessage
        }
        let target = CloudflareRelayFrame.hex(SHA256.hash(data: endpointPublicKey))
        let body = AdmitRequest(endpointId: approvingKey.endpointID, targetEndpointId: target,
                                signingKey: endpointPublicKey.base64URL, kind: kind, relayEnabled: relayEnabled)
        let reply: EndpointReply = try await act(.admit, account: account, key: approvingKey, body: json(body))
        guard reply.endpointId == target else { throw RemoteError.invalidResponse }
        return target
    }

    public func connectTicket(account: CloudflareRelayAccount,
                              key: CloudflareRelayEndpointKey) async throws -> ConnectTicket {
        let body = EndpointReply(endpointId: key.endpointID)
        let reply: ConnectTicket = try await act(.connect, account: account, key: key, body: json(body))
        guard Self.validCredential(reply.ticket), Self.isFuture(reply.expiresAt) else {
            throw RemoteError.invalidResponse
        }
        return reply
    }

    public func revoke(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                       targetEndpointID: String) async throws {
        guard CloudflareRelayFrame.isDigest(targetEndpointID), targetEndpointID != key.endpointID else {
            throw RemoteError.invalidMessage
        }
        let body = RevokeRequest(endpointId: key.endpointID, targetEndpointId: targetEndpointID)
        let reply: EndpointReply = try await act(.revoke, account: account, key: key, body: json(body))
        guard reply.endpointId == targetEndpointID else { throw RemoteError.invalidResponse }
    }

    public func beginCanonicalClientAdmission(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey
    ) async throws -> CanonicalClientAdmissionClaim {
        let purpose = CloudflareRelayEndpointKey.Purpose.canonicalRouteAdmit
        let input = ChallengeRequest(endpointId: key.endpointID, purpose: purpose.rawValue)
        let challenge: ChallengeReply = try await post("\(account.path)/endpoint-challenge", json(input))
        guard Self.isFuture(challenge.expiresAt), Self.validCredential(challenge.nonce) else { throw RemoteError.invalidResponse }
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key.rawRepresentation)
        let request = EnrollmentRoutingRequest(account: account.anchor, challenge: challenge.nonce,
            endpoint: EnrollmentSigningIdentity(signingKey.publicKey), relayAccountId: account.id.uuidString.lowercased(),
            relayOrigin: relay.canonicalOrigin)
        return try CanonicalClientAdmissionClaim(request: SignedAccountEnrollment(request, signer: signingKey),
                                                 expiresAt: challenge.expiresAt)
    }

    public func prepareCanonicalClientAdmission(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, claim: CanonicalClientAdmissionClaim,
        authorization: SignedAccountEnrollment, binding: EnrollmentAccountBinding, location: SignedAccountEnrollment,
        membership: EnrollmentMembershipCheckpoint
    ) throws -> CanonicalClientAdmissionSubmission {
        let authority = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        let selected = try location.verify(EnrollmentRelayLocation.self, signer: authority)
        let grant = try authorization.verify(EnrollmentRoutingAuthorization.self, signer: authority)
        let signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key.rawRepresentation)
        let clientIdentity = EnrollmentSigningIdentity(signingKey.publicKey)
        let request = try claim.request.verify(EnrollmentRoutingRequest.self, signer: clientIdentity)
        guard Self.isFuture(claim.expiresAt), Self.validCredential(request.challenge), request == grant.request,
              grant.role == "client", request.endpoint == clientIdentity,
              request.account == account.anchor, selected.account == account.anchor,
              request.relayAccountId == account.id.uuidString.lowercased(), selected.relayAccountId == request.relayAccountId,
              request.relayOrigin == relay.canonicalOrigin, selected.relayOrigin == request.relayOrigin,
              grant.locationSequence == selected.sequence, try grant.locationDigest == location.digest(EnrollmentRelayLocation.self),
              (1...9_007_199_254_740_991).contains(membership.sequence), CloudflareRelayFrame.isDigest(membership.digest),
              grant.membershipSequence == membership.sequence, grant.membershipHead == membership.digest else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        let body = try json(CanonicalClientAdmissionBody(endpointId: key.endpointID, signingKey: key.publicKey.base64URL,
            genesis: binding.genesis, location: location, authorization: authorization))
        let nonce = request.challenge
        let signature = try key.proof(for: relay, anchor: account.anchor, purpose: .canonicalRouteAdmit, nonce: nonce, body: body)
        return CanonicalClientAdmissionSubmission(relay: relay, account: account, endpointID: key.endpointID,
                                                  expiresAt: claim.expiresAt, nonce: nonce, signature: signature, body: body)
    }

    public func submitCanonicalClientAdmission(_ submission: CanonicalClientAdmissionSubmission) async throws {
        guard relay == submission.relay, Self.isFuture(submission.expiresAt) else { throw RemoteError.invalidMessage }
        let reply: EndpointReply = try await post("\(submission.account.path)/actions/canonical-route-admit", submission.body,
                                                  proof: (submission.nonce, submission.signature))
        guard reply.endpointId == submission.endpointID else { throw RemoteError.invalidResponse }
    }

    func act<Response: Decodable>(_ purpose: CloudflareRelayEndpointKey.Purpose,
                                  account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                  body: Data, bearer: String? = nil,
                                  distinguishLeaseRequired: Bool = false) async throws -> Response {
        let intent = ChallengeRequest(endpointId: key.endpointID, purpose: purpose.rawValue)
        let challenge: ChallengeReply = try await post(
            "\(account.path)/endpoint-challenge", json(intent), bearer: bearer
        )
        guard Self.isFuture(challenge.expiresAt) else { throw RemoteError.invalidResponse }
        let proof = try key.proof(for: relay, anchor: account.anchor, purpose: purpose,
                                  nonce: challenge.nonce, body: body)
        return try await send("POST", path: "\(account.path)/actions/\(purpose.rawValue)", body: body, bearer: bearer,
                              proof: (challenge.nonce, proof), distinguishLeaseRequired: distinguishLeaseRequired)
    }

    func actForApprovalApplicant<Response: Decodable & Sendable>(
        session: Session, key: CloudflareRelayEndpointKey, expectedAnchor: String?, body: Data
    ) async throws -> (value: Response, anchor: String) {
        guard session.origin == relay, Self.isFuture(session.expiresAt) else { throw RemoteError.authenticationRequired }
        let scope = "v1/accounts/\(session.accountId.uuidString.lowercased())"
        let purpose = CloudflareRelayEndpointKey.Purpose.approvalApplicant
        let intent = ChallengeRequest(endpointId: key.endpointID, purpose: purpose.rawValue)
        let challenge: ApprovalApplicantChallenge = try await post("\(scope)/endpoint-challenge", json(intent), bearer: session.session)
        guard Self.isFuture(challenge.expiresAt), CloudflareRelayFrame.isDigest(challenge.anchor),
              expectedAnchor == nil || expectedAnchor == challenge.anchor else { throw RemoteError.wrongPeer }
        let proof = try key.proof(for: relay, anchor: challenge.anchor, purpose: purpose,
                                  nonce: challenge.nonce, body: body)
        let value: Response = try await post("\(scope)/actions/\(purpose.rawValue)", body, bearer: session.session,
                                             proof: (challenge.nonce, proof))
        return (value, challenge.anchor)
    }

    private struct ApprovalApplicantChallenge: Decodable {
        let nonce: String
        let expiresAt: Int64
        let anchor: String
    }

    private func post<Response: Decodable>(_ path: String, _ body: Data, bearer: String? = nil,
                                          proof: (nonce: String, signature: String)? = nil) async throws -> Response {
        try await send("POST", path: path, body: body, bearer: bearer, proof: proof)
    }

    private func send<Response: Decodable>(_ method: String, path: String, body: Data? = nil, bearer: String? = nil,
                                          proof: (nonce: String, signature: String)? = nil,
                                          distinguishLeaseRequired: Bool = false) async throws -> Response {
        let url = relay.appending(path: path)
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer {
            guard Self.validCredential(bearer) else { throw RemoteError.authenticationRequired }
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        if let proof {
            request.setValue(proof.nonce, forHTTPHeaderField: "MyTerm-Nonce")
            request.setValue(proof.signature, forHTTPHeaderField: "MyTerm-Signature")
        }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request, delegate: CloudflareRelayNoRedirect()) }
        catch { throw RelayHTTPClient.classify(error) }
        guard let http = response as? HTTPURLResponse, let responseURL = http.url,
              relay.hasSameOrigin(as: responseURL) else { throw RemoteError.unsafeRedirect }
        if (300..<400).contains(http.statusCode) { throw RemoteError.unsafeRedirect }
        if http.statusCode == 401 { throw RemoteError.authenticationRequired }
        if distinguishLeaseRequired, http.statusCode == 409, data.count <= 1_024,
           (try? JSONDecoder().decode(ActionFailure.self, from: data).error) == "relay_write_lease_required" {
            throw RelayWriteLeaseRequired()
        }
        guard (200..<300).contains(http.statusCode) else { throw RemoteError.server(status: http.statusCode) }
        guard data.count <= 65_536 else { throw RemoteError.messageTooLarge }
        do { return try JSONDecoder().decode(Response.self, from: data) }
        catch { throw RemoteError.invalidResponse }
    }

    private struct ActionFailure: Decodable {
        let error: String
    }

    private func json(_ body: some Encodable) throws -> Data {
        try JSONEncoder().encode(body)
    }

    private static func validCredential(_ text: String) -> Bool {
        guard text.utf8.count <= 128, let decoded = Data(base64URL: text) else { return false }
        return decoded.count == 32 && decoded.base64URL == text
    }

    private static func isFuture(_ milliseconds: Int64) -> Bool {
        Double(milliseconds) / 1_000 > Date().timeIntervalSince1970
    }

    private struct SessionRequest: Encodable {
        let code: String
        let codeVerifier: String
        let redirectUri: String
    }

    private struct Capabilities: Decodable {
        let `protocol`: Int
        let schema: Int
        let features: [String]
    }

    private struct ChallengeRequest: Encodable { let endpointId: String; let purpose: String }
    private struct ChallengeReply: Decodable { let nonce: String; let expiresAt: Int64 }
    private struct GenesisRequest: Encodable { let endpointId: String; let anchor: String; let signingKey: String }
    private struct GenesisReply: Decodable { let anchor: String; let endpointId: String }
    private struct EndpointReply: Codable { let endpointId: String }
    private struct RevokeRequest: Encodable { let endpointId: String; let targetEndpointId: String }
    private struct CanonicalClientAdmissionBody: Encodable {
        let endpointId: String
        let signingKey: String
        let genesis: SignedAccountEnrollment
        let location: SignedAccountEnrollment
        let authorization: SignedAccountEnrollment
    }

    private struct AdmitRequest: Encodable {
        let endpointId: String
        let targetEndpointId: String
        let signingKey: String
        let kind: EndpointKind
        let relayEnabled: Bool
    }
}

extension CloudflareRelayClient {
    public struct MoveInstallationChallenge: Decodable, Sendable {
        public let challenge: String
        public let commitDigest: String
        public let expiresAt: Int64
    }

    public struct MoveActivationChallenge: Decodable, Sendable {
        public let challenge: String
        public let commitDigest: String
        public let directoryReceiptDigest: String
        public let expiresAt: Int64
        public let inboxGeneration: String?
        public let locationDigest: String
        public let snapshotDigest: String
    }

    public struct MoveInstallationStatus: Decodable, Sendable {
        public let commitDigest: String
        public let snapshotDigest: String?
        public let stateRevision: Int64?
        public let pendingOperations: Int?
        public let acknowledgementsRemaining: Int?
    }

    public struct MoveActivationStatus: Decodable, Sendable {
        public let account: String
        public let commitDigest: String
        public let inboxGeneration: String?
        public let locationDigest: String
        public let locationSequence: Int64
        public let activation: SignedAccountEnrollment
        public let activationReceipt: SignedAccountEnrollment
    }

    public func signSourceMoveManifest(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                       transfer: AccountRelayMoveSealer.Transfer, fence: SignedAccountEnrollment,
                                       source: MoveSigningIdentity, membership: EnrollmentMembershipCheckpoint) async throws -> SignedAccountEnrollment {
        struct Request: Encodable {
            let endpointId: String
            let requestId: String
            let ticketDigest: String
            let chunks: [AccountRelayMoveSealer.Transfer.Chunk]
            let sections: [AccountRelayMoveSealer.Transfer.SectionDescriptor]
        }
        let cut = try fence.verify(AccountRelayMoveSourceFence.self, signer: source.signingKey)
        let fenceDigest = try fence.digest(AccountRelayMoveSourceFence.self)
        guard source.origin == relay.canonicalOrigin, cut.sourceOrigin == source.origin, cut.account == account.anchor,
              cut.sourceAccountId == account.id.uuidString.lowercased(),
              cut.requestId == transfer.requestId, cut.ticketDigest == transfer.ticketDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let input = Request(endpointId: key.endpointID, requestId: transfer.requestId, ticketDigest: transfer.ticketDigest,
                            chunks: transfer.chunks, sections: transfer.sections)
        let signed: SignedAccountEnrollment = try await act(.moveSourceManifest, account: account, key: key, body: json(input))
        let manifest = try signed.verify(AccountRelayMoveManifest.self, signer: source.signingKey)
        guard manifest.matches(transfer), manifest.account == cut.account, manifest.authorizationDigest == cut.authorizationDigest,
              manifest.fenceDigest == fenceDigest, manifest.previous == cut.previous, manifest.sourceAccountId == cut.sourceAccountId,
              manifest.sourceOrigin == cut.sourceOrigin, manifest.membershipHead == membership.digest,
              manifest.membershipSequence == membership.sequence else { throw RemoteError.invalidResponse }
        return signed
    }

    public func reserveMove(signedIn session: Session, genesis: SignedAccountEnrollment,
                            sourceLocation: SignedAccountEnrollment, requiredFeatures: [String],
                            requestNonce: Data, expiresAt: Int64) async throws -> SignedAccountEnrollment {
        struct Request: Encodable {
            let expiresAt: Int64
            let genesis: SignedAccountEnrollment
            let requestNonce: String
            let requiredFeatures: [String]
            let sourceLocation: SignedAccountEnrollment
        }
        guard requestNonce.count == 32, Self.isFuture(expiresAt) else { throw RemoteError.invalidMessage }
        guard session.origin == relay, Self.isFuture(session.expiresAt) else { throw RemoteError.authenticationRequired }
        let capabilities: Capabilities = try await send("GET", path: "v1/capabilities")
        guard capabilities.protocol == 1, capabilities.features.contains("live-source-account-move-v1"),
              requiredFeatures.allSatisfy(capabilities.features.contains) else { throw RemoteError.unsupportedVersion }
        let input = Request(expiresAt: expiresAt, genesis: genesis, requestNonce: requestNonce.base64URL,
                            requiredFeatures: requiredFeatures, sourceLocation: sourceLocation)
        return try await movePost("move-reservation", session: session, input: input)
    }

    /// Uploads the exact accepted manifest and encrypted chunks. Keep the transfer and evidence
    /// together so an interrupted upload can send the same immutable bytes again.
    public func prepareMove(signedIn session: Session, transfer: AccountRelayMoveSealer.Transfer,
                            authorization: SignedAccountEnrollment, fence: SignedAccountEnrollment,
                            genesis: SignedAccountEnrollment, location: SignedAccountEnrollment,
                            manifest: SignedAccountEnrollment, source: MoveSigningIdentity,
                            destination: MoveSigningIdentity) async throws -> SignedAccountEnrollment {
        struct ManifestInput: Encodable {
            let authorization: SignedAccountEnrollment
            let fence: SignedAccountEnrollment
            let genesis: SignedAccountEnrollment
            let location: SignedAccountEnrollment
            let manifest: SignedAccountEnrollment
        }
        let decoded = try manifest.verify(AccountRelayMoveManifest.self, signer: source.signingKey)
        let manifestDigest = try manifest.digest(AccountRelayMoveManifest.self)
        guard relay.canonicalOrigin == destination.origin, decoded.sourceOrigin == source.origin, decoded.matches(transfer),
              try decoded.fenceDigest == fence.digest(AccountRelayMoveSourceFence.self),
              try decoded.previous == location.digest(EnrollmentRelayLocation.self) else { throw AccountEnrollmentError.invalidArtifact }
        let manifestInput = ManifestInput(authorization: authorization, fence: fence, genesis: genesis, location: location, manifest: manifest)
        let accepted: MoveManifestReply = try await movePost("move-stage/manifest", session: session, input: manifestInput)
        guard accepted.manifestDigest == manifestDigest else { throw RemoteError.invalidResponse }
        try await uploadMoveChunks(transfer.ciphertext, ticketDigest: transfer.ticketDigest, session: session)
        let ready: SignedAccountEnrollment = try await movePost("move-stage/prepare", session: session, input: ["ticketDigest": transfer.ticketDigest])
        let prepared = try ready.verify(AccountRelayMovePrepared.self, signer: destination.signingKey)
        guard prepared.destinationOrigin == destination.origin, prepared.destinationAccountId == session.accountId.uuidString.lowercased(),
              prepared.account == decoded.account, prepared.authorizationDigest == decoded.authorizationDigest,
              prepared.directoryReceiptDigest == transfer.directoryReceiptDigest, prepared.snapshotDigest == transfer.snapshotDigest,
              prepared.fenceDigest == decoded.fenceDigest, prepared.manifestDigest == manifestDigest, prepared.previous == decoded.previous,
              prepared.membershipHead == decoded.membershipHead, prepared.membershipSequence == decoded.membershipSequence,
              prepared.requestId == decoded.requestId, prepared.ticketDigest == decoded.ticketDigest else { throw RemoteError.invalidResponse }
        return ready
    }

    /// Stages the immutable encrypted transfer. Retain the same transfer for an interrupted upload.
    public func stageRecoveryMove(
        signedIn session: Session, transfer: AccountRelayRecoveryTransfer, genesis: SignedAccountEnrollment,
        location: SignedAccountEnrollment, destination: MoveSigningIdentity
    ) async throws {
        struct Request: Encodable {
            let chunks: [AccountRelayMoveSealer.Transfer.Chunk]
            let consent: SignedAccountEnrollment
            let fence: SignedAccountEnrollment
            let genesis: SignedAccountEnrollment
            let location: SignedAccountEnrollment
            let manifest: AccountRelayRecoveryManifest
            let stop: SignedAccountEnrollment
        }
        let ticket = try transfer.ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let ticketDigest = try transfer.ticket.digest(AccountRelayMoveTicket.self)
        let manifest = transfer.manifest
        let manifestDigest = try manifest.validatedDigest()
        guard destination.origin == relay.canonicalOrigin, ticket.destinationOrigin == destination.origin,
              ticket.destinationAccountId == session.accountId.uuidString.lowercased(), ticket.signingKey == destination.signingKey,
              Self.isFuture(ticket.expiresAt), ticket.account == manifest.account, ticketDigest == manifest.ticketDigest,
              try ticket.account == genesis.digest(EnrollmentAccountGenesis.self),
              try ticket.previous == location.digest(EnrollmentRelayLocation.self) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        var ciphertext: [Data] = []
        let chunkSize = 48 * 1_024
        for artifact in manifest.artifacts {
            guard let kind = AccountRelayMoveSealer.Section(rawValue: artifact.kind), let frame = transfer.sealedSections[kind] else {
                throw AccountEnrollmentError.invalidArtifact
            }
            for offset in stride(from: 0, to: frame.count, by: chunkSize) {
                ciphertext.append(frame.subdata(in: offset..<min(offset + chunkSize, frame.count)))
            }
        }
        let chunks = ciphertext.map { part in
            let digest = SHA256.hash(data: part).map { String(format: "%02x", $0) }.joined()
            return AccountRelayMoveSealer.Transfer.Chunk(digest: digest, size: part.count)
        }
        let input = Request(chunks: chunks, consent: transfer.consent, fence: transfer.fence, genesis: genesis,
            location: location, manifest: manifest, stop: transfer.stop)
        let accepted: MoveManifestReply = try await movePost("move-stage/recovery-manifest", session: session, input: input)
        guard accepted.manifestDigest == manifestDigest else { throw RemoteError.invalidResponse }
        try await uploadMoveChunks(ciphertext, ticketDigest: ticketDigest, session: session)
    }

    /// Obtains the destination's signed receipt after staging the recovery transfer.
    public func prepareRecoveryMove(signedIn session: Session, transfer: AccountRelayRecoveryTransfer,
                                    destination: MoveSigningIdentity) async throws -> SignedAccountEnrollment {
        let ticket = try transfer.ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        guard destination.origin == relay.canonicalOrigin, ticket.destinationOrigin == destination.origin,
              ticket.destinationAccountId == session.accountId.uuidString.lowercased(), ticket.signingKey == destination.signingKey else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let receipt: SignedAccountEnrollment = try await movePost("move-stage/prepare", session: session,
            input: ["ticketDigest": transfer.manifest.ticketDigest])
        try transfer.verifyPrepared(receipt, ticket: ticket)
        return receipt
    }

    private struct MoveManifestReply: Decodable { let manifestDigest: String }

    private func uploadMoveChunks(_ ciphertext: [Data], ticketDigest: String, session: Session) async throws {
        struct Chunk: Encodable { let bytes: String; let index: Int; let ticketDigest: String }
        struct Response: Decodable { let stored: Bool }
        for (index, bytes) in ciphertext.enumerated() {
            try Task.checkCancellation()
            let chunk = Chunk(bytes: bytes.base64URL, index: index, ticketDigest: ticketDigest)
            let response: Response = try await movePost("move-stage/chunk", session: session, input: chunk)
            guard response.stored else { throw RemoteError.invalidResponse }
        }
    }

    public func recordMoveCommit(signedIn session: Session, commit: SignedAccountEnrollment,
                                 previousLocation: SignedAccountEnrollment) async throws -> String {
        struct Request: Encodable { let commit: SignedAccountEnrollment; let sourceLocation: SignedAccountEnrollment }
        struct Response: Decodable { let commitDigest: String }
        let input = Request(commit: commit, sourceLocation: previousLocation)
        let response: Response = try await movePost("move-stage/commit", session: session, input: input)
        guard try response.commitDigest == commit.digest(AccountRelayMoveCommit.self) else { throw RemoteError.invalidResponse }
        return response.commitDigest
    }

    public func recordRecoveryMoveCommit(signedIn session: Session, commit: SignedAccountEnrollment,
                                         previousLocation: SignedAccountEnrollment) async throws -> String {
        struct Request: Encodable { let commit: SignedAccountEnrollment; let sourceLocation: SignedAccountEnrollment }
        struct Response: Decodable { let commitDigest: String }
        let input = Request(commit: commit, sourceLocation: previousLocation)
        let response: Response = try await movePost("move-stage/commit", session: session, input: input)
        guard try response.commitDigest == commit.digest(AccountRelayRecoveryCommit.self) else { throw RemoteError.invalidResponse }
        return response.commitDigest
    }

    /// Releases a staged recovery after the authority has cancelled its exact source stop.
    public func abortStagedRecovery(signedIn session: Session, transfer: AccountRelayRecoveryTransfer,
                                    resume: SignedAccountEnrollment) async throws {
        struct Request: Encodable {
            let fence: SignedAccountEnrollment
            let resume: SignedAccountEnrollment
            let ticketDigest: String
        }
        struct Response: Decodable {
            let requestId: String
            let aborted: Bool
        }
        let ticket = try recoveryCancellationTicket(transfer, session: session)
        let result: Response = try await movePost("move-stage/abort", session: session,
            input: Request(fence: transfer.fence, resume: resume, ticketDigest: transfer.manifest.ticketDigest))
        guard result.aborted, result.requestId == ticket.requestId else { throw RemoteError.invalidResponse }
    }

    func recoveryCancellationTicket(_ transfer: AccountRelayRecoveryTransfer, session: Session) throws -> AccountRelayMoveTicket {
        let ticket = try transfer.ticket.read(AccountRelayMoveTicket.self)
        guard ticket.destinationOrigin == relay.canonicalOrigin, session.isBound(to: relay),
              ticket.destinationAccountId == session.accountId.uuidString.lowercased(),
              ticket.account == transfer.manifest.account,
              try transfer.ticket.digest(AccountRelayMoveTicket.self) == transfer.manifest.ticketDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return ticket
    }

    public func moveInstallationChallenge(signedIn session: Session, commitDigest: String) async throws -> MoveInstallationChallenge {
        let challenge: MoveInstallationChallenge = try await movePost("move-stage/install-options", session: session, input: ["commitDigest": commitDigest])
        guard challenge.commitDigest == commitDigest, Self.validCredential(challenge.challenge), Self.isFuture(challenge.expiresAt) else {
            throw RemoteError.invalidResponse
        }
        return challenge
    }

    public func installMove(signedIn session: Session, authorization: SignedAccountEnrollment) async throws -> MoveInstallationStatus {
        try await movePost("move-stage/install", session: session, input: ["proof": authorization])
    }

    public func installRecoveryMove(signedIn session: Session, authorization: SignedAccountEnrollment,
                                    commit signedCommit: SignedAccountEnrollment, manifest: AccountRelayRecoveryManifest,
                                    binding: EnrollmentAccountBinding) async throws -> MoveInstallationStatus {
        let authority = try binding.verifiedAuthority(pinnedAnchor: manifest.account)
        let commit = try signedCommit.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authority)
        guard commit.account == manifest.account, location.account == manifest.account,
              location.relayOrigin == relay.canonicalOrigin, location.relayAccountId == session.accountId.uuidString.lowercased(),
              try manifest.validatedDigest() == commit.manifestDigest,
              try manifest.installationSnapshotDigest() == commit.snapshotDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let status = try await installMove(signedIn: session, authorization: authorization)
        guard try status.commitDigest == signedCommit.digest(AccountRelayRecoveryCommit.self),
              status.snapshotDigest == commit.snapshotDigest, status.pendingOperations == 0,
              status.acknowledgementsRemaining == nil, let revision = status.stateRevision,
              manifest.omittedSections.contains("currentState") ? revision == 0 : revision > 0 else {
            throw RemoteError.invalidResponse
        }
        return status
    }

    public func moveActivationChallenge(signedIn session: Session, commitDigest: String) async throws -> MoveActivationChallenge {
        let challenge: MoveActivationChallenge = try await movePost("move-stage/activate-options", session: session, input: ["commitDigest": commitDigest])
        guard challenge.commitDigest == commitDigest, Self.validCredential(challenge.challenge), Self.isFuture(challenge.expiresAt),
              challenge.inboxGeneration.map(CloudflareRelayFrame.isDigest) ?? true,
              [challenge.directoryReceiptDigest, challenge.locationDigest, challenge.snapshotDigest].allSatisfy(CloudflareRelayFrame.isDigest) else {
            throw RemoteError.invalidResponse
        }
        return challenge
    }

    public func activateMove(signedIn session: Session, authorization: SignedAccountEnrollment,
                             commit: SignedAccountEnrollment, destination: MoveSigningIdentity,
                             binding: EnrollmentAccountBinding, pinnedAnchor: String) async throws -> MoveActivationStatus {
        guard destination.origin == relay.canonicalOrigin else { throw RemoteError.wrongPeer }
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let ordered = try commit.verify(AccountRelayMoveCommit.self, signer: authority)
        let approved = try authorization.verify(AccountRelayMoveActivation.self, signer: authority)
        guard approved.account == pinnedAnchor, approved.destinationOrigin == destination.origin,
              approved.destinationAccountId == session.accountId.uuidString.lowercased(),
              approved.inboxGeneration == ordered.inboxGeneration,
              approved.directoryReceiptDigest == ordered.directoryReceiptDigest, approved.snapshotDigest == ordered.snapshotDigest,
              try approved.commitDigest == commit.digest(AccountRelayMoveCommit.self),
              try approved.locationDigest == ordered.location.digest(EnrollmentRelayLocation.self) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let result: MoveActivationStatus = try await movePost("move-stage/activate", session: session, input: ["proof": authorization])
        let location = try AccountRelayMoveActivation.verify(result.activation, receipt: result.activationReceipt,
            commit: commit, destination: destination, binding: binding, pinnedAnchor: pinnedAnchor)
        guard result.account == pinnedAnchor, location.relayAccountId == session.accountId.uuidString.lowercased(),
              result.inboxGeneration == ordered.inboxGeneration,
              try result.commitDigest == commit.digest(AccountRelayMoveCommit.self),
              try result.locationDigest == ordered.location.digest(EnrollmentRelayLocation.self),
              result.locationSequence == location.sequence else { throw RemoteError.invalidResponse }
        return result
    }

    /// Makes the committed recovery snapshot available for reconciliation.
    public func activateRecoveryMove(signedIn session: Session, authorization: SignedAccountEnrollment,
                                     commit: SignedAccountEnrollment, destination: MoveSigningIdentity,
                                     binding: EnrollmentAccountBinding, pinnedAnchor: String) async throws -> MoveActivationStatus {
        guard destination.origin == relay.canonicalOrigin else { throw RemoteError.wrongPeer }
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let ordered = try commit.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try ordered.location.verify(EnrollmentRelayLocation.self, signer: authority)
        let commitDigest = try commit.digest(AccountRelayRecoveryCommit.self)
        let locationDigest = try ordered.location.digest(EnrollmentRelayLocation.self)
        let approved = try authorization.verify(AccountRelayRecoveryActivation.self, signer: authority)
        guard ordered.account == pinnedAnchor, location.account == pinnedAnchor, location.relayOrigin == destination.origin,
              location.relayAccountId == session.accountId.uuidString.lowercased(),
              EnrollmentRelayLocation.accepts(origin: destination.origin, accountID: location.relayAccountId),
              location.sequence > 0, location.previous == ordered.previous,
              CloudflareRelayFrame.isDigest(ordered.ticketDigest),
              ordered.inboxGeneration == AccountRelayRecoveryManifest.inboxGeneration(for: ordered.ticketDigest),
              try approved.matches(commit: ordered, commitDigest: commitDigest, location: location) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let result: MoveActivationStatus = try await movePost("move-stage/activate", session: session, input: ["proof": authorization])
        try AccountRelayRecoveryActivation.verify(result.activation, receipt: result.activationReceipt, ordered: ordered,
            commitDigest: commitDigest, location: location, destination: destination, authority: authority)
        guard result.account == pinnedAnchor, result.commitDigest == commitDigest, result.inboxGeneration == ordered.inboxGeneration,
              result.locationDigest == locationDigest, result.locationSequence == location.sequence else {
            throw RemoteError.invalidResponse
        }
        return result
    }

    func movePost<Response: Decodable>(_ path: String, session: Session, input: some Encodable) async throws -> Response {
        guard session.origin == relay, Self.isFuture(session.expiresAt) else { throw RemoteError.authenticationRequired }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try await post("v1/accounts/\(session.accountId.uuidString.lowercased())/\(path)", encoder.encode(input), bearer: session.session)
    }
}

public struct CanonicalClientAdmissionClaim: Sendable {
    public let request: SignedAccountEnrollment
    public let expiresAt: Int64
}

public struct CanonicalClientAdmissionSubmission: Sendable {
    fileprivate let relay: RelayEndpoint
    fileprivate let account: CloudflareRelayAccount
    fileprivate let endpointID: String
    fileprivate let expiresAt: Int64
    fileprivate let nonce: String
    fileprivate let signature: String
    fileprivate let body: Data
}

struct EnrollmentRoutingRequest: AccountEnrollmentStatement, Equatable {
    static let signingPurpose = "relay-routing-request"
    let account: String
    let challenge: String
    let endpoint: EnrollmentSigningIdentity
    let relayAccountId: String
    let relayOrigin: String
}

struct EnrollmentRoutingAuthorization: AccountEnrollmentStatement {
    static let signingPurpose = "relay-routing-authorization"
    let locationDigest: String
    let locationSequence: Int64
    let membershipHead: String
    let membershipSequence: Int64
    let request: EnrollmentRoutingRequest
    let role: String
}

final class CloudflareRelayNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
