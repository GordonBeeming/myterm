import CryptoKit
import Foundation
import Testing

@testable import MyTermRemote

// The Mac app's and the phone's halves of what `myterm-server enrollment` does. They are driven by
// Services/relay-cloudflare/test/account.test.mjs, which serves the relay and runs the server.
#if os(macOS)
private let fixtureEnvironment = ProcessInfo.processInfo.environment

/// Makes an account the way the Mac app does, with history behind it, for a server to adopt.
@Test(.enabled(if: fixtureEnvironment["MYTERM_ACCOUNT_FIXTURE_OUTPUT"] != nil))
func macAppAccountForServerAdoption() async throws {
    let fixture = try AccountFixture()
    let signedIn = try await fixture.signIn()
    let founder = Curve25519.Signing.PrivateKey()
    let route = try CloudflareRelayEndpointKey(rawRepresentation: founder.rawRepresentation)
    let directory = fixture.output.deletingLastPathComponent().appendingPathComponent("mac-authority", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    let authority = LocalEnrollmentAuthorityClient(executable: fixture.executable, stateDirectory: directory)
    let binding = try await authority.bootstrap(firstClient: founder)
    let account = try CloudflareRelayAccount(id: signedIn.accountId, anchor: binding.anchor)
    try await fixture.client.establish(account: account, key: route, signedIn: signedIn)
    // An account from before relay sharing has only its history: no location and no directory key.
    let shared = fixtureEnvironment["MYTERM_ACCOUNT_FIXTURE_EARLY"] == nil
    let founderAgreement = P256.KeyAgreement.PrivateKey()
    if shared {
        _ = try await authority.initializeRelayLocation(relay: fixture.relay, relayAccountID: account.id,
            signedBy: founder, binding: binding, pinnedAnchor: account.anchor)
        _ = try await authority.registerDirectoryKey(binding: binding, role: .client, identity: founder,
                                                     agreement: founderAgreement)
    }
    var admitted: [EnrollmentSigningIdentity] = []
    for _ in 0..<2 {
        let phone = Curve25519.Signing.PrivateKey()
        if shared {
            let applicant = try CloudflareApprovalRendezvous(relay: fixture.client, applicant: signedIn,
                signingKey: phone, agreementKey: P256.KeyAgreement.PrivateKey())
            try await applicant.publishApplicant()
            let approver = try CloudflareApprovalRendezvous(relay: fixture.client, approver: account,
                rendezvousID: applicant.rendezvousID, code: applicant.approvalCode, signingKey: founder,
                agreementKey: founderAgreement)
            async let confirmedApplicant = applicant.authenticate()
            async let confirmedApprover = approver.authenticate()
            _ = try await (confirmedApplicant, confirmedApprover)
            async let finishApplicant = applicant.completeAsApplicant(secrets: FixtureSecrets())
            async let finishApprover: Void = approver.completeAsApprover(in: authority)
            _ = try await (finishApplicant, finishApprover)
        } else {
            _ = try await authority.manage(SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
                actor: EnrollmentSigningIdentity(founder.publicKey),
                change: .approveClient(SignedAccountEnrollment(ClientApprovalProof(account: binding.anchor,
                    applicant: EnrollmentSigningIdentity(phone.publicKey),
                    approver: EnrollmentSigningIdentity(founder.publicKey),
                    transcriptDigest: String(repeating: "a", count: 64),
                    expiresAt: Int64(Date().timeIntervalSince1970) + 60), signer: phone))), signer: founder))
        }
        admitted.append(EnrollmentSigningIdentity(phone.publicKey))
    }
    let removed = try #require(admitted.last)
    _ = try await authority.manage(SignedAccountEnrollment(ManageServerEnrollment(account: binding.anchor,
        actor: EnrollmentSigningIdentity(founder.publicKey), change: .removeIdentity(removed)), signer: founder))
    if shared {
        _ = try await fixture.client.synchronizeRoutingRemovals(account: account, key: route, binding: binding,
                                                                authority: authority)
    }
    let adoption: [String: String] = [
        "relayURL": fixture.relay.canonicalOrigin, "accountID": account.id.uuidString.lowercased(),
        "anchor": account.anchor, "authorityDirectory": directory.path,
        "founderSeed": founder.rawRepresentation.base64URL, "name": "Adopted Mac account",
    ]
    let devices = try ["kept": #require(admitted.first).id, "removed": removed.id]
    try fixture.write(["adoption": adoption, "devices": devices])
}

/// Changes an account whose authority folder a server also uses, as the Mac app does.
@Test(.enabled(if: fixtureEnvironment["MYTERM_MAC_CHANGE_DIRECTORY"] != nil))
func macAppChangesAnAccountAServerHolds() async throws {
    let binary = try #require(fixtureEnvironment["MYTERM_ENROLLMENT_RUST_BINARY"])
    let directory = try #require(fixtureEnvironment["MYTERM_MAC_CHANGE_DIRECTORY"])
    let anchor = try #require(fixtureEnvironment["MYTERM_MAC_CHANGE_ANCHOR"])
    let encoded = try #require(fixtureEnvironment["MYTERM_MAC_CHANGE_SEED"])
    let seed = try #require(Data(base64URL: encoded))
    let founder = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    let authority = LocalEnrollmentAuthorityClient(executable: URL(fileURLWithPath: binary),
                                                   stateDirectory: URL(fileURLWithPath: directory, isDirectory: true))
    let phone = Curve25519.Signing.PrivateKey()
    _ = try await authority.manage(SignedAccountEnrollment(ManageServerEnrollment(account: anchor,
        actor: EnrollmentSigningIdentity(founder.publicKey),
        change: .approveClient(SignedAccountEnrollment(ClientApprovalProof(account: anchor,
            applicant: EnrollmentSigningIdentity(phone.publicKey),
            approver: EnrollmentSigningIdentity(founder.publicKey),
            transcriptDigest: String(repeating: "a", count: 64),
            expiresAt: Int64(Date().timeIntervalSince1970) + 60), signer: phone))), signer: founder))
}

/// Plays the phone asking to be let in, and leaves approving it to whoever reads the request.
@Test(.enabled(if: fixtureEnvironment["MYTERM_APPLICANT_FIXTURE_OUTPUT"] != nil))
func phoneApplicantForServerApproval() async throws {
    let fixture = try AccountFixture(outputVariable: "MYTERM_APPLICANT_FIXTURE_OUTPUT")
    let signedIn = try await fixture.signIn()
    let signing = Curve25519.Signing.PrivateKey()
    let applicant = try CloudflareApprovalRendezvous(relay: fixture.client, applicant: signedIn,
        signingKey: signing, agreementKey: P256.KeyAgreement.PrivateKey())
    try await applicant.publishApplicant()
    try fixture.write(["requestID": applicant.rendezvousID, "code": applicant.approvalCode.digits])
    let binding = try await applicant.authenticate()
    #expect(binding.approverRole == .server)
    // Verifies the history, this phone's admission and that the approver is one of the account's servers.
    let secrets = FixtureSecrets()
    let account = try await applicant.completeAsApplicant(secrets: secrets, deviceName: "Test\u{202E} phone")
    #expect(account.anchor == binding.accountAnchor)
    let key = try CloudflareRelayEndpointKey(rawRepresentation: signing.rawRepresentation)
    _ = try await fixture.client.connectTicket(account: .init(id: signedIn.accountId, anchor: account.anchor), key: key)
    try await readAndEditLayout(fixture, account: .init(id: signedIn.accountId, anchor: account.anchor), key: key)
}

/// When a test asks for it: opens what the servers wrote, then changes it as a newer app might.
private func readAndEditLayout(_ fixture: AccountFixture, account: CloudflareRelayAccount,
                               key: CloudflareRelayEndpointKey) async throws {
    guard let encoded = fixtureEnvironment["MYTERM_LAYOUT_FIXTURE_KEY"],
          let renamed = fixtureEnvironment["MYTERM_LAYOUT_FIXTURE_RENAME"] else { return }
    let layoutKey = try JSONDecoder().decode(AccountLayoutKey.self, from: Data(encoded.utf8))
    let stored = try await fixture.client.readCurrentState(account: account, key: key)
    var layout = try AccountLayoutSeal.open(stored.ciphertext, key: layoutKey, anchor: account.anchor)
    #expect(try AccountLayoutSeal.header(of: stored.ciphertext).revision == stored.revision)
    #expect(layout.servers.map(\.name) == ["First server", "Second server"])
    let index = try #require(layout.servers.firstIndex { $0.id == renamed })
    layout.servers[index].name = "Renamed in an app"
    layout.servers[index].unknownFields.values["laterField"] = .string("kept")
    layout.unknownFields.values["laterSection"] = .object(["nested": .array([.integer(1), .number(1.5), .null, .bool(true)])])
    let sealed = try AccountLayoutSeal.seal(layout, key: layoutKey, anchor: account.anchor,
                                            revision: stored.revision + 1)
    _ = try await fixture.client.writeCurrentState(account: account, key: key,
                                                   expectedRevision: stored.revision, ciphertext: sealed)
}

private struct AccountFixture {
    let relay: RelayEndpoint
    let client: CloudflareRelayClient
    let executable: URL
    let output: URL
    private let code: String

    init(outputVariable: String = "MYTERM_ACCOUNT_FIXTURE_OUTPUT") throws {
        let origin = try #require(fixtureEnvironment["MYTERM_FIXTURE_ORIGIN"])
        relay = try RelayEndpoint(#require(URL(string: origin)))
        code = try #require(fixtureEnvironment["MYTERM_FIXTURE_CODE"])
        let binary = try #require(fixtureEnvironment["MYTERM_ENROLLMENT_RUST_BINARY"])
        executable = URL(fileURLWithPath: binary)
        let path = try #require(fixtureEnvironment[outputVariable])
        output = URL(fileURLWithPath: path)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureRelay.self]
        client = CloudflareRelayClient(relay: relay, session: URLSession(configuration: configuration))
    }

    func signIn() async throws -> CloudflareRelayClient.Session {
        let redirect = try #require(URL(string: "myterm-companion://auth/callback"))
        let attempt = try SignInAttempt(relay: relay, redirectURI: redirect)
        let callback = try #require(URL(string: "\(redirect.absoluteString)?code=\(code)&state=\(attempt.state)"))
        return try await client.exchange(attempt: attempt, callback: callback)
    }

    /// Whole or not at all, because the other process polls for it.
    func write(_ value: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: value).write(to: output, options: .atomic)
    }
}

private final class FixtureSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { lock.withLock { _ = values.removeValue(forKey: account) } }
}

/// Sends the relay's requests to the plain local bridge in front of the Worker.
private final class FixtureRelay: URLProtocol, @unchecked Sendable {
    private static let local = URLSession(configuration: .ephemeral)
    private let lock = NSLock()
    private var pending: URLSessionDataTask?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let bridge = fixtureEnvironment["MYTERM_FIXTURE_BRIDGE"], bridge.hasPrefix("http://127.0.0.1:"),
              let original = request.url, let target = URL(string: bridge + original.path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        var forwarded = URLRequest(url: target, timeoutInterval: request.timeoutInterval)
        forwarded.httpMethod = request.httpMethod
        forwarded.httpBody = FixtureRequestBody.read(request)
        for header in ["Content-Type", "Authorization", "MyTerm-Nonce", "MyTerm-Signature"] {
            forwarded.setValue(request.value(forHTTPHeaderField: header), forHTTPHeaderField: header)
        }
        let task = Self.local.dataTask(with: forwarded) { [weak self] data, response, error in
            guard let self else { return }
            guard let data, let response = response as? HTTPURLResponse,
                  let restored = HTTPURLResponse(url: original, statusCode: response.statusCode,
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
    }

    override func stopLoading() {
        lock.withLock {
            pending?.cancel()
            pending = nil
        }
    }
}

private enum FixtureRequestBody {
    static func read(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(buffer, count: count)
        }
    }
}
#endif
