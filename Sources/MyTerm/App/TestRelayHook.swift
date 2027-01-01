#if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
import AuthenticationServices
import Foundation
import MyTermRemote
import os
import Security

/// Points a development build made for a local run at a relay on this machine, under the real
/// relay's name so that signed origins are unchanged. Only `script/run_account_dev.sh` compiles it.
///
/// A build that has it refuses to start without a complete, loopback-only configuration, so a run
/// that loses its environment can never reach the real relay instead.
enum TestRelayHook {
    struct Configuration: Sendable {
        let address: String
        let signIn: URL
        let authority: Data
    }

    static let relayHost = "myterm-relay-beta.gordonbeeming.dev"
    private static let installed = OSAllocatedUnfairLock<Configuration?>(initialState: nil)
    static var configuration: Configuration? { installed.withLock { $0 } }

    static func installOrExit(environment: [String: String] = ProcessInfo.processInfo.environment) {
        do {
            let configuration = try read(environment)
            installed.withLock { $0 = configuration }
        } catch {
            FileHandle.standardError.write(Data("MyTerm test relay: \(error.localizedDescription)\n".utf8))
            exit(78)
        }
        URLProtocol.registerClass(TestRelayProtocol.self)
        CloudflareRelaySocket.testSocketTask.withLock { $0 = { TestRelayConnections.socketTask(for: $0) } }
    }

    struct Refusal: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func read(_ environment: [String: String]) throws -> Configuration {
        guard let address = environment["MYTERM_TEST_RELAY_ADDRESS"],
              let authorityPath = environment["MYTERM_TEST_RELAY_CA"],
              let signInText = environment["MYTERM_TEST_RELAY_SIGNIN"] else {
            throw Refusal("MYTERM_TEST_RELAY_ADDRESS, MYTERM_TEST_RELAY_CA and MYTERM_TEST_RELAY_SIGNIN are all required")
        }
        guard let server = URLComponents(string: "https://" + address), isLoopback(server.host), server.port != nil else {
            throw Refusal("the relay address must be a loopback address and port")
        }
        guard let signIn = URL(string: signInText), signIn.scheme == "http", isLoopback(signIn.host) else {
            throw Refusal("the sign-in address must be a loopback http address")
        }
        let pem = try String(contentsOfFile: authorityPath, encoding: .utf8)
        let body = pem.components(separatedBy: .newlines).filter { !$0.hasPrefix("-----") }.joined()
        guard let authority = Data(base64Encoded: body),
              SecCertificateCreateWithData(nil, authority as CFData) != nil else {
            throw Refusal("the certificate authority file is not one PEM certificate")
        }
        return Configuration(address: address, signIn: signIn, authority: authority)
    }

    private static func isLoopback(_ host: String?) -> Bool {
        host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// The same address on this machine's TLS bridge.
    static func redirected(_ url: URL, to configuration: Configuration, scheme: String) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let bridge = URLComponents(string: "https://" + configuration.address) else { return nil }
        components.scheme = scheme
        components.host = bridge.host
        components.port = bridge.port
        return components.url
    }

    /// Stands in for the system sign-in sheet, and for nothing after it.
    @MainActor
    static func authenticationSession() -> CompanionAuthenticationSession {
        CompanionAuthenticationSession(prepareCallback: { _ in }, makeSession: { url, _, completion in
            TestPasskeySession(page: url, completion: completion)
        })
    }
}

/// Has the local harness answer the passkey page, which hands back the address to return to.
@MainActor
private final class TestPasskeySession: CompanionBrowserSession {
    weak var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)?
    var prefersEphemeralWebBrowserSession = false
    private let page: URL
    private let completion: ASWebAuthenticationSession.CompletionHandler
    private var task: Task<Void, Never>?

    init(page: URL, completion: @escaping ASWebAuthenticationSession.CompletionHandler) {
        self.page = page
        self.completion = completion
    }

    func start() -> Bool {
        guard let signIn = TestRelayHook.configuration?.signIn else { return false }
        task = Task { [page, completion] in
            do {
                struct Answer: Decodable { let callback: URL }
                var request = URLRequest(url: signIn)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(["url": page.absoluteString])
                let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw TestRelayHook.Refusal("the harness did not sign in")
                }
                completion(try JSONDecoder().decode(Answer.self, from: data).callback, nil)
            } catch {
                completion(nil, error)
            }
        }
        return true
    }

    func cancel() { task?.cancel() }
}

/// Trusts the run's own certificate authority for the relay's name, and nothing else.
private final class TestRelayTrust: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let configuration = TestRelayHook.configuration,
              let authority = SecCertificateCreateWithData(nil, configuration.authority as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, TestRelayHook.relayHost as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [authority] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum TestRelayConnections {
    static let session = URLSession(configuration: .ephemeral, delegate: TestRelayTrust(), delegateQueue: nil)

    static func socketTask(for request: URLRequest) -> URLSessionWebSocketTask {
        var redirected = request
        // A request that cannot be redirected goes nowhere rather than to the real relay.
        redirected.url = request.url.flatMap { url in
            TestRelayHook.configuration.flatMap { TestRelayHook.redirected(url, to: $0, scheme: "wss") }
        } ?? URL(string: "wss://127.0.0.1:1")
        return session.webSocketTask(with: redirected)
    }
}

/// Sends the shared session's requests for the relay to the bridge instead.
private final class TestRelayProtocol: URLProtocol, @unchecked Sendable {
    private let pending = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == TestRelayHook.relayHost }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let original = request.url, let configuration = TestRelayHook.configuration,
                  let local = TestRelayHook.redirected(original, to: configuration, scheme: "https") else {
                throw URLError(.badURL)
            }
            var forwarded = request
            forwarded.url = local
            forwarded.httpBody = try Self.body(of: request)
            let task = TestRelayConnections.session.dataTask(with: forwarded) { [weak self] data, response, error in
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
            pending.withLock { $0 = task }
            task.resume()
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        pending.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// The loading system turns a body into a stream before a protocol sees it.
    private static func body(of request: URLRequest) throws -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { throw stream.streamError ?? URLError(.cannotDecodeRawData) }
            if count == 0 { return body }
            body.append(contentsOf: buffer[0..<count])
        }
    }
}
#endif
