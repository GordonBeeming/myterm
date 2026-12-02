import CryptoKit
import Foundation
import Testing

@testable import MyTermRemote

@Test func sourceMoveUsesExactPasskeyAndSignedBindingsForFinishReplayAndAbort() async throws {
    let fixture = try SourceMoveFixture.shared.get()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SourceMoveURLProtocol.self]
    let client = CloudflareRelayClient(relay: fixture.relay, session: URLSession(configuration: config))
    let redirect = try #require(URL(string: "myterm-dev://companion-auth/callback"))
    let attempt = try SignInAttempt(relay: fixture.relay, redirectURI: redirect)
    let callback = try #require(URL(string: "\(redirect.absoluteString)?state=\(attempt.state)&code=source-fixture"))
    let session = try await client.exchange(attempt: attempt, callback: callback)
    let context = try fixture.context()
    let challenge = try await client.requestSourceMoveConfirmation(signedIn: session, context: context)
    #expect(challenge.challenge == fixture.challenge)
    #expect(challenge.rpId == "source.example.com")
    let grant = try challenge.signExportGrant(for: context, signedBy: fixture.issuer)
    let approval = try fixture.approval(grant: grant)
    let membership = EnrollmentMembershipCheckpoint(sequence: 0, digest: fixture.binding.anchor)
    let issuer = EnrollmentSigningIdentity(fixture.issuer.publicKey)
    let assertion = try fixture.assertion(id: 1)
    let submission = try client.prepareSourceMoveSubmission(context: context, challenge: challenge, grant: grant,
        authorization: approval, assertion: assertion, issuer: issuer, knownMembership: membership)

    #expect(throws: RemoteError.invalidMessage) {
        try client.prepareSourceMoveSubmission(context: context, challenge: challenge, grant: grant, authorization: approval,
            assertion: fixture.assertion(id: 1, origin: "https://other.example.com"), issuer: issuer, knownMembership: membership)
    }
    #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try client.prepareSourceMoveSubmission(context: context, challenge: challenge, grant: grant, authorization: approval,
            assertion: assertion, issuer: issuer, knownMembership: EnrollmentMembershipCheckpoint(sequence: 1, digest: membership.digest))
    }

    let completed = try await client.finishSourceMove(signedIn: session, submission: submission)
    #expect(completed.sourceIdentity.signingKey == fixture.sourceIdentity.signingKey)
    #expect(completed.stateRevision == 5)
    #expect(completed.pendingOperations == 2)
    let recovered = try await client.finishSourceMove(signedIn: session, submission: submission, pinnedSourceIdentity: completed.sourceIdentity)
    let recoveredDigest = try recovered.receipt.digest(AccountRelayMoveSourceFence.self)
    let completedDigest = try completed.receipt.digest(AccountRelayMoveSourceFence.self)
    #expect(recoveredDigest == completedDigest)
    let wrongSource = CloudflareRelayClient.MoveSigningIdentity(origin: fixture.relay.canonicalOrigin,
        signingKey: EnrollmentSigningIdentity(fixture.issuer.publicKey))
    await #expect(throws: RemoteError.wrongPeer) {
        try await client.finishSourceMove(signedIn: session, submission: submission, pinnedSourceIdentity: wrongSource)
    }
    let wrongFence = try client.prepareSourceMoveSubmission(context: context, challenge: challenge, grant: grant,
        authorization: approval, assertion: fixture.assertion(id: 2), issuer: issuer, knownMembership: membership)
    await #expect(throws: RemoteError.invalidResponse) {
        try await client.finishSourceMove(signedIn: session, submission: wrongFence)
    }
    let signedAbort = try fixture.abort(requestID: context.requestID)
    try await client.abortSourceMove(signedIn: session, context: context, abort: signedAbort)
    let wrongAbort = try fixture.abort(requestID: String(repeating: "0", count: 64))
    await #expect(throws: AccountEnrollmentError.invalidCheckpoint) {
        try await client.abortSourceMove(signedIn: session, context: context, abort: wrongAbort)
    }

    let otherRelay = try RelayEndpoint(#require(URL(string: "https://other.example.com")))
    let other = CloudflareRelayClient(relay: otherRelay, session: URLSession(configuration: config))
    await #expect(throws: RemoteError.authenticationRequired) {
        try await other.finishSourceMove(signedIn: session, submission: submission)
    }
}

private struct SourceMoveFixture: Sendable {
    static let shared = Result { try SourceMoveFixture() }
    let relay: RelayEndpoint
    let sourceID = UUID()
    let destinationID = UUID()
    let authority = Curve25519.Signing.PrivateKey()
    let issuer = Curve25519.Signing.PrivateKey()
    let sourceKey = Curve25519.Signing.PrivateKey()
    let binding: EnrollmentAccountBinding
    let location: SignedAccountEnrollment
    let ticket: SignedAccountEnrollment
    let destinationIdentity: CloudflareRelayClient.MoveSigningIdentity
    let previous: String
    let ticketDigest: String
    let requestID = String(repeating: "a", count: 64)
    let features = ["opaque-account-state-v1", "pending-operation-inbox-v1"]
    let challenge = Data(repeating: 32, count: 32).base64URL
    let bearer = Data(repeating: 7, count: 32).base64URL
    let expires = Int64(Date.now.timeIntervalSince1970 * 1_000) + 55_000

    var sourceIdentity: CloudflareRelayClient.MoveSigningIdentity {
        .init(origin: relay.canonicalOrigin, signingKey: EnrollmentSigningIdentity(sourceKey.publicKey))
    }

    init() throws {
        relay = try RelayEndpoint(#require(URL(string: "https://source.example.com")))
        let founder = Curve25519.Signing.PrivateKey()
        let genesis = try SignedAccountEnrollment(EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(founder.publicKey),
            authority: EnrollmentSigningIdentity(authority.publicKey)), signer: founder)
        binding = try EnrollmentAccountGenesis.binding(from: genesis)
        let old = EnrollmentRelayLocation(account: binding.anchor, sequence: 0, previous: binding.anchor,
            relayOrigin: relay.canonicalOrigin, relayAccountId: sourceID.uuidString.lowercased())
        location = try SignedAccountEnrollment(old, signer: authority)
        previous = try location.digest(EnrollmentRelayLocation.self)
        let key = Curve25519.Signing.PrivateKey()
        destinationIdentity = .init(origin: "https://destination.example.com", signingKey: EnrollmentSigningIdentity(key.publicKey))
        let transferKey = P256.KeyAgreement.PrivateKey()
        ticket = try SignedAccountEnrollment(AccountRelayMoveTicket(account: binding.anchor,
            destinationAccountId: destinationID.uuidString.lowercased(), destinationOrigin: destinationIdentity.origin,
            expiresAt: expires + 25_000, previous: previous, requestId: requestID, requiredFeatures: features,
            signingKey: destinationIdentity.signingKey, sourceOrigin: relay.canonicalOrigin,
            transferKey: transferKey.publicKey.x963Representation.base64URL, transferSuite: "HPKE-P256-HKDF-SHA256-AES-256-GCM"), signer: key)
        ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
    }

    func context() throws -> CloudflareRelayClient.SourceMoveContext {
        try .init(binding: binding, pinnedAnchor: binding.anchor, sourceLocation: location, ticket: ticket,
                  destination: destinationIdentity, destinationAccountID: destinationID, requestID: requestID, requiredFeatures: features)
    }

    func assertion(id: UInt8, origin: String? = nil) throws -> CloudflareRelayClient.SourceMovePasskeyAssertion {
        let body = ["type": "webauthn.get", "origin": origin ?? relay.canonicalOrigin, "challenge": challenge]
        return try .init(credentialID: Data([id]), clientDataJSON: Self.json(body), authenticatorData: Data(repeating: 3, count: 37),
                         signature: Data([4, 5]), userHandle: Data(repeating: 6, count: 32))
    }

    func approval(grant: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try signed("relay-move-source-authorization", [
            "account": binding.anchor, "challenge": challenge, "expiresAt": expires,
            "grantDigest": Self.digest("relay-move-export", grant), "issuerEndpointId": EnrollmentSigningIdentity(issuer.publicKey).id,
            "issuerKey": issuer.publicKey.rawRepresentation.base64URL, "membershipHead": binding.anchor, "membershipSequence": 0,
            "previous": previous, "requestId": requestID, "sourceAccountId": sourceID.uuidString.lowercased(),
            "sourceOrigin": relay.canonicalOrigin, "ticketDigest": ticketDigest,
        ])
    }

    func abort(requestID: String) throws -> SignedAccountEnrollment {
        try signed("relay-move-source-abort", ["account": binding.anchor, "previous": previous, "requestId": requestID,
            "sourceAccountId": sourceID.uuidString.lowercased(), "sourceOrigin": relay.canonicalOrigin, "ticketDigest": ticketDigest])
    }

    private func signed(_ purpose: String, _ fields: [String: Any]) throws -> SignedAccountEnrollment {
        let statement = try Self.json(fields)
        let signature = try authority.signature(for: Data("myterm-account-v1:\(purpose)\u{0}".utf8) + statement)
        return try Self.decodeEnvelope(["statement": statement.base64URL, "signature": signature.base64URL])
    }

    static func digest(_ purpose: String, _ value: SignedAccountEnrollment) throws -> String {
        let signed = try transcript(purpose, value)
        return SHA256.hash(data: signed.message).map { String(format: "%02x", $0) }.joined()
    }

    func verifies(_ purpose: String, actual: SignedAccountEnrollment, expected: SignedAccountEnrollment) throws -> Bool {
        let received = try Self.transcript(purpose, actual)
        let expected = try Self.transcript(purpose, expected)
        return received.message == expected.message && authority.publicKey.isValidSignature(received.signature, for: received.message)
    }

    private static func transcript(_ purpose: String, _ value: SignedAccountEnrollment) throws -> (message: Data, signature: Data) {
        struct Envelope: Decodable { let statement: String; let signature: String }
        let envelope = try JSONDecoder().decode(Envelope.self, from: JSONEncoder().encode(value))
        let statement = try #require(Data(base64URL: envelope.statement))
        let signature = try #require(Data(base64URL: envelope.signature))
        return (Data("myterm-account-v1:\(purpose)\u{0}".utf8) + statement, signature)
    }

    static func decodeEnvelope(_ fields: Any) throws -> SignedAccountEnrollment {
        try JSONDecoder().decode(SignedAccountEnrollment.self, from: Self.json(fields))
    }

    static func json(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

private final class SourceMoveURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let fixture = try SourceMoveFixture.shared.get()
            let url = try #require(request.url)
            try #require(fixture.relay.hasSameOrigin(as: url))
            let base = "/v1/accounts/" + fixture.sourceID.uuidString.lowercased()
            let responseBody: Data
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            let payload = request.httpMethod == "POST" ? try readBody() : Data()
            switch url.path {
            case "/v1/passkeys/session":
                try #require(bearer == nil)
                responseBody = try SourceMoveFixture.json(["accountId": fixture.sourceID.uuidString,
                    "expiresAt": fixture.expires + 900_000, "session": fixture.bearer])
            case "/v1/move-identity":
                try #require(request.httpMethod == "GET" && bearer == nil)
                responseBody = try SourceMoveFixture.json(["origin": fixture.relay.canonicalOrigin,
                    "signingKey": fixture.sourceKey.publicKey.rawRepresentation.base64URL])
            case base + "/move-source/options":
                try verifyRequest(bearer, fixture, payload)
                let expected = ["previous": fixture.previous, "requestId": fixture.requestID, "ticketDigest": fixture.ticketDigest]
                let encoded = try SourceMoveFixture.json(expected)
                try #require(payload == encoded)
                responseBody = try SourceMoveFixture.json(["expiresAt": fixture.expires, "publicKey": [
                    "challenge": fixture.challenge, "rpId": "source.example.com", "timeout": 55_000, "userVerification": "required",
                ]])
            case base + "/move-source/finish":
                try verifyRequest(bearer, fixture, payload)
                responseBody = try finishReply(fixture, payload)
            case base + "/move-source/abort":
                try verifyRequest(bearer, fixture, payload)
                let fields = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
                try #require(Set(fields.keys) == ["abort", "genesis"])
                let abort = try SourceMoveFixture.decodeEnvelope(fields["abort"] as Any)
                let expectedAbort = try fixture.abort(requestID: fixture.requestID)
                let genesis = try SourceMoveFixture.decodeEnvelope(fields["genesis"] as Any)
                let verified = try fixture.verifies("relay-move-source-abort", actual: abort, expected: expectedAbort)
                try #require(verified && genesis == fixture.binding.genesis)
                responseBody = try SourceMoveFixture.json(["aborted": true, "requestId": fixture.requestID])
            default:
                throw URLError(.badServerResponse)
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: responseBody)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private func verifyRequest(_ bearer: String?, _ fixture: SourceMoveFixture, _ payload: Data) throws {
        try #require(request.httpMethod == "POST" && bearer == "Bearer " + fixture.bearer)
        try #require(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        try #require(request.value(forHTTPHeaderField: "MyTerm-Signature") == nil)
        let decoded = try JSONSerialization.jsonObject(with: payload)
        let canonical = try SourceMoveFixture.json(decoded)
        try #require(payload == canonical)
    }

    private func finishReply(_ fixture: SourceMoveFixture, _ payload: Data) throws -> Data {
        let fields = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        try #require(Set(fields.keys) == ["authorization", "credential", "genesis", "grant", "location", "ticket"])
        for (key, expected) in [("genesis", fixture.binding.genesis), ("location", fixture.location), ("ticket", fixture.ticket)] {
            let decoded = try SourceMoveFixture.decodeEnvelope(fields[key] as Any)
            try #require(decoded == expected)
        }
        let grant = try SourceMoveFixture.decodeEnvelope(fields["grant"] as Any)
        let approval = try SourceMoveFixture.decodeEnvelope(fields["authorization"] as Any)
        let expectedApproval = try fixture.approval(grant: grant)
        let verified = try fixture.verifies("relay-move-source-authorization", actual: approval, expected: expectedApproval)
        try #require(verified)
        let credential = try #require(fields["credential"] as? [String: Any])
        let id = try #require(credential["id"] as? String)
        try #require(credential["type"] as? String == "public-key" && credential["rawId"] as? String == id)
        let response = try #require(credential["response"] as? [String: String])
        let assertion = try fixture.assertion(id: 1)
        try #require(response == ["clientDataJSON": assertion.clientDataJSON.base64URL,
            "authenticatorData": assertion.authenticatorData.base64URL, "signature": assertion.signature.base64URL,
            "userHandle": assertion.userHandle.base64URL])
        let approvalDigest = try SourceMoveFixture.digest("relay-move-source-authorization", approval)
        let fence = try SignedAccountEnrollment(AccountRelayMoveSourceFence(account: fixture.binding.anchor,
            authorizationDigest: id == Data([2]).base64URL ? String(repeating: "b", count: 64) : approvalDigest,
            pendingOperations: 2, previous: fixture.previous, requestId: fixture.requestID,
            sourceAccountId: fixture.sourceID.uuidString.lowercased(), sourceOrigin: fixture.relay.canonicalOrigin,
            stateRevision: 5, ticketDigest: fixture.ticketDigest), signer: fixture.sourceKey)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fence))
        return try SourceMoveFixture.json(["requestId": fixture.requestID, "ticketDigest": fixture.ticketDigest,
            "stateRevision": 5, "pendingOperations": 2, "receipt": encoded])
    }

    private func readBody() throws -> Data {
        if let bytes = request.httpBody { return bytes }
        let stream = try #require(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw URLError(.cannotDecodeContentData) }
            if count == 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }
}
