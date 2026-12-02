#if os(macOS)
import CryptoKit
import Foundation
import Testing

@testable import MyTermRemote

@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] != nil))
func canonicalRoutingProjectionResumesAfterLostAcknowledgement() async throws {
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let authority = LocalEnrollmentAuthorityClient(executable: URL(fileURLWithPath: binary), stateDirectory: directory)
    let founder = Curve25519.Signing.PrivateKey()
    let binding = try await authority.bootstrap(firstClient: founder)
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let account = try CloudflareRelayAccount(id: UUID(), anchor: binding.anchor)
    let key = try CloudflareRelayEndpointKey(rawRepresentation: founder.rawRepresentation)
    let location = try await authority.initializeRelayLocation(relay: relay, relayAccountID: account.id,
        signedBy: founder, binding: binding, pinnedAnchor: account.anchor)
    let removal = ManageServerEnrollment(account: account.anchor, actor: EnrollmentSigningIdentity(founder.publicKey),
        change: .removeIdentity(EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey)))
    _ = try await authority.manage(SignedAccountEnrollment(removal, signer: founder))
    let initial = EnrollmentMembershipCheckpoint(sequence: 0, digest: account.anchor)
    let signed = try await authority.routingRemovals(after: initial)
    let page = try signed.verify(EnrollmentRoutingRemovalPage.self, signer: binding.verifiedAuthority(pinnedAnchor: account.anchor))
    RoutingProjectionFixture.state.withLock { state in
        state = .init(initial: initial, relay: relay, account: account, key: key, genesis: binding.genesis,
                      location: location, page: signed, through: page.through)
    }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [RoutingProjectionFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = CloudflareRelayClient(relay: relay, session: session)

    await #expect(throws: RemoteError.offline) {
        try await client.synchronizeRoutingRemovals(account: account, key: key, binding: binding, authority: authority)
    }
    #expect(RoutingProjectionFixture.state.withLock { $0?.publications } == 1)
    let resumed = try await client.synchronizeRoutingRemovals(account: account, key: key, binding: binding, authority: authority)
    #expect(resumed == page.through)
    #expect(RoutingProjectionFixture.state.withLock { $0?.publications } == 1)
}

private final class RoutingProjectionFixture: URLProtocol, @unchecked Sendable {
    enum Refusal: Error {
        case requestScope, proof, receipts, publishedPage, response, requestBody
    }
    struct Context: Sendable {
        let initial: EnrollmentMembershipCheckpoint
        let relay: RelayEndpoint
        let account: CloudflareRelayAccount
        let key: CloudflareRelayEndpointKey
        let genesis: SignedAccountEnrollment
        let location: SignedAccountEnrollment
        let page: SignedAccountEnrollment
        let through: EnrollmentMembershipCheckpoint
        var publications = 0
    }

    struct Action: Decodable {
        let endpointId: String
        let genesis: SignedAccountEnrollment
        let location: SignedAccountEnrollment
        let page: SignedAccountEnrollment?
    }

    final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Context?

        func withLock<T>(_ body: (inout Context?) throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body(&value)
        }
    }

    static let state = State()
    private static let nonce = Data(repeating: 7, count: 32).base64URL
    private let purpose = CloudflareRelayEndpointKey.Purpose.canonicalRouteRemovals

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let body = try Self.state.withLock { saved -> Data in
                guard var fixture = saved, let url = request.url, fixture.relay.hasSameOrigin(as: url),
                      request.httpMethod == "POST", request.value(forHTTPHeaderField: "Authorization") == nil else {
                    throw Refusal.requestScope
                }
                let path = "/v1/accounts/\(fixture.account.id.uuidString.lowercased())"
                if url.path == "\(path)/endpoint-challenge" {
                    let expiry = Int64(Date().addingTimeInterval(60).timeIntervalSince1970 * 1_000)
                    return Data("{\"nonce\":\"\(Self.nonce)\",\"expiresAt\":\(expiry)}".utf8)
                }
                let bytes = try payload()
                let transcript = ["myterm-relay-endpoint-v1", fixture.relay.canonicalOrigin, fixture.account.anchor,
                    fixture.key.endpointID, purpose.rawValue, Self.nonce, SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()]
                    .joined(separator: "\n")
                let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: fixture.key.publicKey)
                guard url.path == "\(path)/actions/\(purpose.rawValue)",
                      request.value(forHTTPHeaderField: "MyTerm-Nonce") == Self.nonce,
                      let signature = request.value(forHTTPHeaderField: "MyTerm-Signature").flatMap(Data.init(base64URL:)),
                      verifier.isValidSignature(signature, for: Data(transcript.utf8)) else {
                    throw Refusal.proof
                }
                let action = try JSONDecoder().decode(Action.self, from: bytes)
                guard action.endpointId == fixture.key.endpointID, action.genesis == fixture.genesis,
                      action.location == fixture.location else { throw Refusal.receipts }
                if let page = action.page {
                    guard page == fixture.page, fixture.publications == 0 else { throw Refusal.publishedPage }
                    fixture.publications += 1
                    saved = fixture
                    throw URLError(.networkConnectionLost)
                }
                return try JSONEncoder().encode(["checkpoint": fixture.publications == 0 ? fixture.initial : fixture.through])
            }
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                 headerFields: ["Content-Type": "application/json"]) else {
                throw Refusal.response
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            if (error as? URLError)?.code != .networkConnectionLost {
                Issue.record("Unexpected routing fixture error: \(error)")
            }
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    private func payload() throws -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { throw Refusal.requestBody }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw Refusal.requestBody }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
#endif
