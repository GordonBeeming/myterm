import Foundation
import MyTermRemote
import XCTest
@testable import MyTerm

/// What `CompanionExternalBrowserAuthenticationTests` and `CompanionExternalBrowserAuthenticationOfflineTests` share.
@MainActor
class CompanionExternalBrowserAuthenticationTestCase: XCTestCase {
    func callback(for attempt: SignInAttempt, code: String) throws -> URL {
        try XCTUnwrap(URL(
            string: "myterm-dev://companion-auth/callback?state=\(attempt.state)&code=\(code)"
        ))
    }
}

@MainActor
final class CompanionExternalBrowserAuthenticationTests: CompanionExternalBrowserAuthenticationTestCase {
    func testFallbackTriggerRequiresExactInitialHTTPSURL() throws {
        let initial = try XCTUnwrap(URL(string: "https://relay.example.test/auth/login?state=one"))
        XCTAssertTrue(CompanionAuthenticationSession.requiresExternalFallback(
            callback: initial, initialURL: initial
        ))
        XCTAssertFalse(CompanionAuthenticationSession.requiresExternalFallback(
            callback: try XCTUnwrap(URL(string: "https://relay.example.test/auth/login?state=two")),
            initialURL: initial
        ))
        XCTAssertFalse(CompanionAuthenticationSession.requiresExternalFallback(
            callback: try XCTUnwrap(URL(string: "myterm-dev://companion-auth/callback")),
            initialURL: initial
        ))
    }

    func testURLDispatcherSwallowsOrphanAuthenticationCallbacksBeforeBrowserRouting() throws {
        let dispatcher = MyTermURLDispatcher()
        let handler = RecordingURLHandler()
        dispatcher.connect(handler: handler)
        let orphan = try XCTUnwrap(URL(
            string: "myterm-dev://companion-auth/callback?state=orphan&code=orphan"
        ))
        let web = try XCTUnwrap(URL(string: "https://example.test/docs"))

        dispatcher.dispatch([orphan, web])

        XCTAssertEqual(handler.received, [web])
    }
}

@MainActor
private final class RecordingURLHandler: MyTermURLHandling {
    private(set) var received: [URL] = []
    func open(_ urls: [URL]) { received.append(contentsOf: urls) }
}
