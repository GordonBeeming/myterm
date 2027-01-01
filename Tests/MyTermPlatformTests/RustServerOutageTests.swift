#if DEBUG
import Darwin
import Foundation
import XCTest
import MyTermContinuity
import MyTermCore
@testable import MyTermPlatform

/// What `RustServerOutageTests` and `RustServerOutageOfflineTests` share.
@MainActor
class RustServerOutageTestCase: XCTestCase {
    var namespaces = [URL]()

    override func tearDown() async throws {
        for namespace in namespaces { try? FileManager.default.removeItem(at: namespace) }
        namespaces.removeAll()
    }
}

/// A server that is down for longer than any attach window must not leave panes needing a click:
/// they wait for one shared probe and reattach together when the server answers.
@MainActor
final class RustServerOutageTests: RustServerOutageTestCase {
    // MARK: Retry classification

    func testOnlyAReattachableOutageIsRetriedAutomatically() {
        let slowStart = LocalRustTerminalError.serviceNotListening("not listening")
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(slowStart, resuming: false))
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.frontendUnavailable, resuming: false))
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.restorePending, resuming: false))
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingServer, resuming: true))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingServer, resuming: false))
        // These end in a manual choice: replacing a shell must never happen on its own.
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingSession, resuming: true))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.sessionEnded("done"), resuming: true))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.server("no"), resuming: true))
    }

    func testTheSlowStartTimeoutKeepsItsUserText() {
        let message = "The service did not open its local socket. See /tmp/service.log."
        XCTAssertEqual(LocalRustTerminalError.serviceNotListening(message).localizedDescription,
                       LocalRustTerminalError.launch(message).localizedDescription)
    }
}
#endif
