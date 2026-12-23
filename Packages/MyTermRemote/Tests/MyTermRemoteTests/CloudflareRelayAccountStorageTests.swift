import CryptoKit
import Foundation
import Testing

@testable import MyTermRemote

@Test func relayWriteLeaseAdoptionOptionsRequiresSignedEndpointAndMatchingOrigin() async throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CloudflareAccountStorageFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = CloudflareRelayClient(relay: relay, session: session)
    let account = try CloudflareAccountStorageFixture.account
    let identity = try await client.writeLeaseAdoptionOptions(account: account, key: CloudflareAccountStorageFixture.key)
    #expect(identity.origin == relay.canonicalOrigin)
    #expect(identity.signingKey == CloudflareAccountStorageFixture.moveSigner)
    await #expect(throws: (any Error).self) {
        try await client.writeLeaseAdoptionOptions(account: account, key: CloudflareRelayEndpointKey())
    }
}

@Test func cloudflareRelayAccountStateUsesSignedCiphertextAndCompareAndSet() async throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CloudflareAccountStorageFixture.self]
    let client = CloudflareRelayClient(relay: relay, session: URLSession(configuration: configuration))
    let account = try CloudflareAccountStorageFixture.account
    let key = CloudflareAccountStorageFixture.key
    let ciphertext = Data([0, 255, 17, 225])

    let state = try await client.readCurrentState(account: account, key: key)
    #expect(state.revision == 3)
    #expect(state.ciphertext == ciphertext)
    let revision = try await client.writeCurrentState(
        account: account, key: key, expectedRevision: 3, ciphertext: ciphertext
    )
    #expect(revision == 4)
    await #expect(throws: RemoteError.server(status: 409)) {
        try await client.writeCurrentState(account: account, key: key, expectedRevision: 2, ciphertext: ciphertext)
    }
    await #expect(throws: RemoteError.invalidResponse) {
        try await client.writeCurrentState(account: account, key: key, expectedRevision: 1, ciphertext: ciphertext)
    }
    await #expect(throws: RemoteError.messageTooLarge) {
        try await client.writeCurrentState(account: account, key: key, expectedRevision: 3, ciphertext: Data(count: 49_025))
    }
}

@Test func cloudflareRelayInboxCarriesEmptyPageCursorsAndAcknowledgesAnExactOperation() async throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CloudflareAccountStorageFixture.self]
    let client = CloudflareRelayClient(relay: relay, session: URLSession(configuration: configuration))
    let account = try CloudflareAccountStorageFixture.account
    let key = CloudflareAccountStorageFixture.key
    let operationID = Data(repeating: 2, count: 16)
    let ciphertext = Data([0, 255, 17, 225])
    let target = CloudflareAccountStorageFixture.issuer
    let expiry = CloudflareAccountStorageFixture.expiry

    try await client.enqueuePendingOperation(account: account, key: key, operationID: operationID,
                                             targetEndpointID: target, expiresAt: expiry, ciphertext: ciphertext)
    let first = try await client.listPendingOperations(account: account, key: key)
    #expect(first.operations.isEmpty)
    let next = try #require(first.next)
    let second = try await client.listPendingOperations(account: account, key: key, after: next)
    #expect(second.next == nil)
    let operation = try #require(second.operations.first)
    #expect(operation.operationID == operationID)
    #expect(operation.issuerEndpointID == target)
    #expect(operation.expiresAt == expiry)
    #expect(operation.ciphertext == ciphertext)
    try await client.acknowledgePendingOperation(account: account, key: key,
                                                 operationID: operation.operationID,
                                                 issuerEndpointID: operation.issuerEndpointID)
    await #expect(throws: RemoteError.invalidMessage) {
        try await client.acknowledgePendingOperation(account: account, key: key,
                                                     operationID: Data([2]), issuerEndpointID: target)
    }
    await #expect(throws: RemoteError.messageTooLarge) {
        try await client.enqueuePendingOperation(account: account, key: key, operationID: operationID,
                                                 targetEndpointID: target, expiresAt: expiry,
                                                 ciphertext: Data(count: 8_193))
    }
}

private let workerdFixtureData = ProcessInfo.processInfo.environment["MYTERM_WORKER_STORAGE_FIXTURE"]
    .map { Data($0.utf8) }

@Test func relayWriteLeaseAcknowledgementRecognizesOnlyTheLeaseRequiredResponse() async throws {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CloudflareAccountStorageFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = CloudflareRelayClient(relay: relay, session: session)
    let account = try CloudflareAccountStorageFixture.account
    let key = CloudflareAccountStorageFixture.key
    let issuer = CloudflareAccountStorageFixture.issuer

    await #expect(throws: RelayWriteLeaseRequired.self) {
        try await client.acknowledgePendingOperation(account: account, key: key,
            operationID: Data(repeating: 3, count: 16), issuerEndpointID: issuer, distinguishLeaseRequired: true)
    }
    await #expect(throws: RemoteError.server(status: 409)) {
        try await client.acknowledgePendingOperation(account: account, key: key,
            operationID: Data(repeating: 4, count: 16), issuerEndpointID: issuer, distinguishLeaseRequired: true)
    }
    await #expect(throws: RemoteError.server(status: 409)) {
        try await client.acknowledgePendingOperation(account: account, key: key,
            operationID: Data(repeating: 3, count: 16), issuerEndpointID: issuer)
    }
}

@Test(.enabled(if: workerdFixtureData != nil))
func nativeSwiftStorageInteroperatesWithWorkerd() async throws {
    let fixture = try WorkerdStorageFixture.configuration()
    let relay = try RelayEndpoint(fixture.origin)
    let account = try CloudflareRelayAccount(id: fixture.accountId, anchor: fixture.anchor)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WorkerdStorageFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = CloudflareRelayClient(relay: relay, session: session)
    let writer = try fixture.endpoint(fixture.writerSeed)
    let reader = try fixture.endpoint(fixture.readerSeed)
    let recipient = try fixture.endpoint(fixture.recipientSeed)
    let key = SymmetricKey(size: .bits256)

    let state = Data(repeating: 53, count: 49_024 - 28)
    let ciphertext = try #require(AES.GCM.seal(state, using: key).combined)
    await #expect(throws: RemoteError.server(status: 404)) {
        try await client.readCurrentState(account: account, key: reader)
    }
    for _ in 0..<2 {
        let revision = try await client.writeCurrentState(account: account, key: writer, expectedRevision: 0,
                                                          ciphertext: ciphertext)
        #expect(revision == 1)
    }
    await #expect(throws: RemoteError.server(status: 409)) {
        let different = try #require(AES.GCM.seal(Data("other state".utf8), using: key).combined)
        return try await client.writeCurrentState(
            account: account, key: writer, expectedRevision: 0, ciphertext: different
        )
    }
    let stored = try await client.readCurrentState(account: account, key: reader)
    #expect(stored.revision == 1)
    #expect(try AES.GCM.open(AES.GCM.SealedBox(combined: stored.ciphertext), using: key) == state)

    let operationID = Data(UUID().uuidString.utf8.prefix(16))
    let command = Data("pending operation".utf8)
    let encryptedCommand = try #require(AES.GCM.seal(command, using: key).combined)
    let expires = Int64((Date().timeIntervalSince1970 + 60) * 1_000)
    try await client.enqueuePendingOperation(account: account, key: writer, operationID: operationID,
                                             targetEndpointID: recipient.endpointID, expiresAt: expires,
                                             ciphertext: encryptedCommand)
    await #expect(throws: RemoteError.server(status: 403)) {
        try await client.listPendingOperations(account: account, key: reader)
    }
    let inbox = try await client.listPendingOperations(account: account, key: recipient)
    #expect(inbox.operations.count == 1)
    #expect(inbox.next == nil)
    let operation = try #require(inbox.operations.first)
    #expect(operation.operationID == operationID)
    #expect(operation.issuerEndpointID == writer.endpointID)
    #expect(operation.expiresAt == expires)
    #expect(try AES.GCM.open(AES.GCM.SealedBox(combined: operation.ciphertext), using: key) == command)

    for _ in 0..<2 {
        try await client.acknowledgePendingOperation(account: account, key: recipient,
                                                     operationID: operationID, issuerEndpointID: writer.endpointID)
    }
    let empty = try await client.listPendingOperations(account: account, key: recipient)
    #expect(empty.operations.isEmpty)
    await #expect(throws: RemoteError.server(status: 409)) {
        try await client.enqueuePendingOperation(account: account, key: writer, operationID: operationID,
                                                 targetEndpointID: recipient.endpointID, expiresAt: expires,
                                                 ciphertext: encryptedCommand)
    }
}

#if os(macOS)
@Test(.enabled(if: ProcessInfo.processInfo.environment["MYTERM_WORKER_APPROVAL_AUTHORIZATION_CODE"] != nil))
func nativeSwiftApprovalInteroperatesWithWorkerd() async throws {
    let fixture = try WorkerdStorageFixture.configuration()
    let relay = try RelayEndpoint(fixture.origin)
    let authorizationCode = try #require(ProcessInfo.processInfo.environment["MYTERM_WORKER_APPROVAL_AUTHORIZATION_CODE"])
    let binary = try #require(ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: local) }
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [WorkerdStorageFixture.self]
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    let client = CloudflareRelayClient(relay: relay, session: session)
    let redirect = try #require(URL(string: "myterm-companion://auth/callback"))
    let login = try SignInAttempt(relay: relay, redirectURI: redirect)
    let callback = try #require(URL(string: "\(redirect.absoluteString)?code=\(authorizationCode)&state=\(login.state)"))
    let signedIn = try await client.exchange(attempt: login, callback: callback)
    let founder = Curve25519.Signing.PrivateKey()
    let founderRoute = try CloudflareRelayEndpointKey(rawRepresentation: founder.rawRepresentation)
    let executable = URL(fileURLWithPath: binary)
    let authority = LocalEnrollmentAuthorityClient(executable: executable,
        stateDirectory: local.appendingPathComponent("authority", isDirectory: true))
    let binding = try await authority.bootstrap(firstClient: founder)
    let account = try CloudflareRelayAccount(id: signedIn.accountId, anchor: binding.anchor)
    try await client.establish(account: account, key: founderRoute, signedIn: signedIn)
    let location = try await authority.initializeRelayLocation(relay: relay, relayAccountID: account.id, signedBy: founder,
                                                               binding: binding, pinnedAnchor: account.anchor)
    let founderAgreement = P256.KeyAgreement.PrivateKey()
    _ = try await authority.registerDirectoryKey(binding: binding, role: .client, identity: founder, agreement: founderAgreement)
    let serverDirectory = local.appendingPathComponent("server", isDirectory: true)
    let enrollmentID = UUID()
    let holder: EnrollmentSigningIdentity = try runEnrollment(binary, "single-use-holder", serverDirectory,
                                                               arguments: [enrollmentID.uuidString])
    let credential = try await authority.issueSingleUseEnrollmentFile(for: holder, attempt: enrollmentID,
        signedBy: founder, binding: binding, pinnedAnchor: account.anchor)
    let server = try requireProvisioned(provision(executable, to: serverDirectory, from: credential.file,
        anchor: account.anchor, name: "Test terminal server", relay: true, operation: "provision-single-use"))
    _ = try await authority.redeem(server.presentation)
    _ = try await authority.prepareLocalRelayPeer(at: serverDirectory, binding: binding, location: location)
    let before: EnrollmentMembershipCheckpoint = try runEnrollment(binary, "relay-membership-checkpoint", serverDirectory)
    let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URL }
    let request: SignedAccountEnrollment = try runEnrollment(binary, "relay-routing-request", serverDirectory,
                                                             input: ["challenge": challenge])
    let grant = try await authority.authorizeRelayRouting(request)
    struct MembershipSync: Encodable {
        let authorization: SignedAccountEnrollment
        let events: [SignedAccountEnrollment]
    }
    let incomplete = try enrollmentProcess(binary, "relay-membership-sync", serverDirectory,
        input: MembershipSync(authorization: grant, events: []))
    #expect(incomplete.status != 0)
    let after: EnrollmentMembershipCheckpoint = try runEnrollment(binary, "relay-membership-checkpoint", serverDirectory)
    #expect(after == before)
    let newSigning = Curve25519.Signing.PrivateKey()
    let newAgreement = P256.KeyAgreement.PrivateKey()
    let applicant = try CloudflareApprovalRendezvous(relay: client, applicant: signedIn,
        signingKey: newSigning, agreementKey: newAgreement)
    try await applicant.publishApplicant()
    let approver = try CloudflareApprovalRendezvous(relay: client, approver: account, rendezvousID: applicant.rendezvousID,
        code: applicant.approvalCode, signingKey: founder, agreementKey: founderAgreement)
    async let confirmedApplicant = applicant.authenticate()
    async let confirmedApprover = approver.authenticate()
    let (candidate, trusted) = try await (confirmedApplicant, confirmedApprover)
    #expect(candidate == trusted)
    #expect(candidate.accountAnchor == binding.anchor)

    let secrets = ApprovalBridgeSecrets()
    async let finishApplicant = applicant.completeAsApplicant(secrets: secrets)
    async let finishApprover: Void = approver.completeAsApprover(in: authority, localServerDirectory: serverDirectory)
    let (approvedBinding, _) = try await (finishApplicant, finishApprover)
    #expect(approvedBinding == binding)
    let store = try EnrollmentMembershipStore(secrets: secrets, binding: binding, pinnedAnchor: account.anchor)
    #expect(try await store.approvedClients().contains(EnrollmentSigningIdentity(newSigning.publicKey)))
    #expect(try await store.directoryAgreementKeys().count == 2)
    let discovered = try #require(await store.servers().first)
    #expect(discovered.membership == .canonical)
    #expect(discovered.request.server == server.server)
    #expect(discovered.request.relayAccess)
    #expect(try await applicant.preparedServerEndpointID == server.server.id)
    await #expect(throws: AccountEnrollmentError.serverRelayNotReady) {
        try await authority.requireReadyLocalRelayServer(at: serverDirectory, pinnedAnchor: binding.anchor)
    }
    let key = try CloudflareRelayEndpointKey(rawRepresentation: newSigning.rawRepresentation)
    _ = try await client.connectTicket(account: account, key: key)
}

private final class ApprovalBridgeSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { lock.withLock { _ = values.removeValue(forKey: account) } }
}
#endif

private final class WorkerdStorageFixture: URLProtocol, @unchecked Sendable {
    struct Configuration: Decodable {
        let origin: URL
        let bridgeOrigin: URL
        let accountId: UUID
        let anchor: String
        let writerSeed: String
        let readerSeed: String
        let recipientSeed: String

        func endpoint(_ seed: String) throws -> CloudflareRelayEndpointKey {
            try CloudflareRelayEndpointKey(rawRepresentation: #require(Data(base64URL: seed)))
        }
    }

    private static let localSession = URLSession(configuration: .ephemeral)
    private let lock = NSLock()
    private var pending: URLSessionDataTask?

    static func configuration() throws -> Configuration {
        let data = try #require(workerdFixtureData)
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        let bridge = configuration.bridgeOrigin
        guard bridge.scheme == "http", bridge.host == "127.0.0.1", bridge.port != nil,
              bridge.user == nil, bridge.password == nil, bridge.query == nil, bridge.fragment == nil,
              bridge.path.isEmpty else {
            throw URLError(.badURL)
        }
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let fixture = try Self.configuration()
            let relay = try RelayEndpoint(fixture.origin)
            guard let originalURL = request.url, relay.hasSameOrigin(as: originalURL),
                  let localURL = URL(string: fixture.bridgeOrigin.absoluteString + originalURL.path),
                  let body = CloudflareAccountStorageFixture.requestBody(request) else {
                throw URLError(.badURL)
            }
            var local = URLRequest(url: localURL, timeoutInterval: request.timeoutInterval)
            local.httpMethod = request.httpMethod
            local.httpBody = body
            for header in ["Content-Type", "Authorization", "MyTerm-Nonce", "MyTerm-Signature"] {
                local.setValue(request.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
            }
            let task = Self.localSession.dataTask(with: local) { [weak self] data, response, error in
                guard let self else { return }
                guard let data, let response = response as? HTTPURLResponse,
                      let restored = HTTPURLResponse(url: originalURL, statusCode: response.statusCode,
                                                     httpVersion: nil, headerFields: nil) else {
                    client?.urlProtocol(self, didFailWithError: error ?? URLError(.badServerResponse))
                    return
                }
                client?.urlProtocol(self, didReceive: restored, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
            lock.withLock {
                pending = task
                task.resume()
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        lock.withLock {
            pending?.cancel()
            pending = nil
        }
    }
}

private final class CloudflareAccountStorageFixture: URLProtocol, @unchecked Sendable {
    static let moveSigner = EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey)
    static let key = CloudflareRelayEndpointKey()
    static let accountID = UUID()
    static let anchor = String(repeating: "b", count: 64)
    static let issuer = String(repeating: "d", count: 64)
    static let expiry = Int64((Date().timeIntervalSince1970 + 3_600) * 1_000)
    static var account: CloudflareRelayAccount {
        get throws { try CloudflareRelayAccount(id: accountID, anchor: anchor) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url, url.host == "relay.example.com", request.httpMethod == "POST",
                  request.value(forHTTPHeaderField: "Authorization") == nil,
                  request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                  let bytes = Self.requestBody(request),
                  let body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  body["endpointId"] as? String == Self.key.endpointID else {
                throw URLError(.badServerResponse)
            }

            let accountPath = "/v1/accounts/\(Self.accountID.uuidString.lowercased())"
            if url.path == "\(accountPath)/endpoint-challenge", let purpose = body["purpose"] as? String {
                let nonce = Self.nonce(for: purpose)
                let expires = Int64((Date().timeIntervalSince1970 + 120) * 1_000)
                reply(url, status: 200, body: "{\"nonce\":\"\(nonce)\",\"expiresAt\":\(expires)}")
                return
            }
            let purpose = url.lastPathComponent
            guard url.path == "\(accountPath)/actions/\(purpose)", try validProof(for: purpose, body: bytes) else {
                throw URLError(.userAuthenticationRequired)
            }
            switch purpose {
            case "write-lease-adoption-options" where body.count == 1:
                let encoded = try JSONEncoder().encode(Self.moveSigner)
                let key = String(decoding: encoded, as: UTF8.self)
                reply(url, status: 200, body: """
                {"origin":"https://relay.example.com","signingKey":\(key)}
                """)
            case "state-read" where body.count == 1:
                reply(url, status: 200, body: #"{"revision":3,"ciphertext":"AP8R4Q"}"#)
            case "state-write" where body["ciphertext"] as? String == "AP8R4Q":
                switch body["expectedRevision"] as? Int {
                case 3: reply(url, status: 200, body: #"{"revision":4}"#)
                case 2: reply(url, status: 409, body: #"{"error":"account_state_revision_conflict"}"#)
                case 1: reply(url, status: 200, body: #"{"revision":4}"#)
                default: throw URLError(.badServerResponse)
                }
            case "inbox-enqueue" where body["targetEndpointId"] as? String == Self.issuer &&
                body["operationId"] as? String == "AgICAgICAgICAgICAgICAg" &&
                body["expiresAt"] as? Int64 == Self.expiry &&
                body["ciphertext"] as? String == "AP8R4Q":
                reply(url, status: 201, body: #"{"queued":true}"#)
            case "inbox-list" where body.count == 1:
                reply(url, status: 200, body: """
                {"operations":[],"next":"\(Self.issuer)/AQEBAQEBAQEBAQEBAQEBAQ"}
                """)
            case "inbox-list" where body["after"] as? String == "\(Self.issuer)/AQEBAQEBAQEBAQEBAQEBAQ":
                reply(url, status: 200, body: """
                {"operations":[{"operationId":"AgICAgICAgICAgICAgICAg","issuerEndpointId":"\(Self.issuer)",
                "expiresAt":\(Self.expiry),"ciphertext":"AP8R4Q"}],"next":null}
                """)
            case "inbox-ack" where body["operationId"] as? String == "AgICAgICAgICAgICAgICAg" &&
                body["issuerEndpointId"] as? String == Self.issuer:
                reply(url, status: 200, body: #"{"acknowledged":true}"#)
            case "inbox-ack" where body["operationId"] as? String == Data(repeating: 3, count: 16).base64URL:
                reply(url, status: 409, body: #"{"error":"relay_write_lease_required"}"#)
            case "inbox-ack" where body["operationId"] as? String == Data(repeating: 4, count: 16).base64URL:
                reply(url, status: 409, body: #"{"error":"move_source_fenced"}"#)
            default: throw URLError(.badServerResponse)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    fileprivate static func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let size = stream.read(&buffer, maxLength: buffer.count)
            if size < 0 { return nil }
            if size == 0 { return bytes }
            bytes.append(contentsOf: buffer.prefix(size))
        }
    }

    private static func nonce(for purpose: String) -> String {
        Data(SHA256.hash(data: Data(purpose.utf8))).base64URL
    }

    private func validProof(for purpose: String, body: Data) throws -> Bool {
        let nonce = Self.nonce(for: purpose)
        guard request.value(forHTTPHeaderField: "MyTerm-Nonce") == nonce,
              let signature = request.value(forHTTPHeaderField: "MyTerm-Signature").flatMap(Data.init(base64URL:)) else {
            return false
        }
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let transcript = [
            "myterm-relay-endpoint-v1", "https://relay.example.com", Self.anchor,
            Self.key.endpointID, purpose, nonce, digest,
        ].joined(separator: "\n")
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: Self.key.publicKey)
        return key.isValidSignature(signature, for: Data(transcript.utf8))
    }

    private func reply(_ url: URL, status: Int, body: String) {
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
