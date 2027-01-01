import AuthenticationServices
import Foundation
import MyTermRemote
import XCTest
@testable import MyTerm

/// What `CompanionAuthenticationCancellationTests` and `CompanionAuthenticationCancellationOfflineTests` share.
@MainActor
class CompanionAuthenticationCancellationTestCase: XCTestCase {
    final class BrowserSession: CompanionBrowserSession {
        weak var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)?
        var prefersEphemeralWebBrowserSession = false
        var cancelled = false
        var canStart = true
        let completion: ASWebAuthenticationSession.CompletionHandler
        init(completion: @escaping ASWebAuthenticationSession.CompletionHandler) {
            self.completion = completion
        }
        func start() -> Bool { canStart }
        func cancel() { cancelled = true }
    }

    func signInInputs() throws -> (SignInAttempt, URL, URL) {
        let endpoint = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let callback = try XCTUnwrap(URL(string: "myterm-dev://companion-auth/callback"))
        let attempt = try SignInAttempt(relay: endpoint, redirectURI: callback)
        return (attempt, try attempt.loginURL(deviceName: "Demo", deviceKind: "host"), callback)
    }
}

@MainActor
final class CompanionAuthenticationCancellationTests: CompanionAuthenticationCancellationTestCase {
    func testCallbackRoutingIsPreparedBeforeTheBrowserStarts() async throws {
        var events: [String] = []
        let (attempt, login, callback) = try signInInputs()
        let auth = CompanionAuthenticationSession(prepareCallback: { scheme in
            events.append("register:\(scheme)")
        }) { _, _, completion in
            events.append("browser")
            completion(callback, nil)
            return BrowserSession(completion: completion)
        }
        let result = try await auth.authenticate(url: login, callbackScheme: "myterm-dev", attempt: attempt)
        XCTAssertEqual(result, callback)
        XCTAssertEqual(events, ["register:myterm-dev", "browser"])
    }

    func testRoutingFailureDoesNotOpenTheBrowser() async throws {
        var browserCreated = false
        let (attempt, login, _) = try signInInputs()
        let auth = CompanionAuthenticationSession(prepareCallback: { _ in
            throw URLError(.cannotFindHost)
        }) { _, _, completion in
            browserCreated = true
            return BrowserSession(completion: completion)
        }
        do {
            _ = try await auth.authenticate(url: login, callbackScheme: "myterm-dev", attempt: attempt)
            XCTFail("Routing failure must stop authentication")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cannotFindHost) }
        XCTAssertFalse(browserCreated)
    }
}
