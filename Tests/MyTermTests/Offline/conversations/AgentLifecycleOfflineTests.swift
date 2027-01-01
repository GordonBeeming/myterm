import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import XCTest
@testable import MyTerm

@MainActor
final class AgentLifecycleOfflineTests: AgentLifecycleTestCase {
    func testAPaneThatReconnectsWithinTheGraceNeverShowsTheReconnectingNotice() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(120)
        let sessionID = try fixture.terminalSessionID()

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        XCTAssertNil(fixture.model.terminalNotices[sessionID], "nothing is shown the moment the connection drops")
        fixture.session.emit(.transportAttached)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    func testAPaneStillReconnectingAfterTheGraceShowsTheNoticeAndClearsItWhenBack() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(40)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        // A busy machine can hold up the timer for seconds, so this waits for the notice itself.
        let deadline = ContinuousClock.now + .seconds(30)
        while fixture.model.terminalNotices[sessionID] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(fixture.model.terminalNotices[sessionID],
                       TerminalPaneNotice(message: "MyTerm server is unavailable.", kind: .reconnecting))

        fixture.session.emit(.transportAttached)
        XCTAssertNil(fixture.model.terminalNotices[sessionID])
    }

    func testAPaneThatIsBackWhenTheTimerFiresShowsNothingEvenIfTheAttachEventWasMissed() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(40)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false
        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.isTransportAttached = true
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(fixture.model.terminalNotices[sessionID], "the pane's own state is checked, not just the events")
    }

    func testAShellThatEndsWhileTheNoticeIsPendingNeverGetsIt() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(60)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false
        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.emit(.processTerminated(exitCode: 0))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNotEqual(fixture.model.terminalNotices[sessionID]?.kind, .reconnecting)
    }

    func testAFailureAfterTheWindowStillShowsTheRecoveryBarAndNothingOverwritesIt() async throws {
        let fixture = try makeFixture(isActive: false)
        fixture.model.reconnectNoticeDelay = .milliseconds(120)
        let sessionID = try fixture.terminalSessionID()
        fixture.session.isTransportAttached = false

        fixture.session.emit(.transportInterrupted("MyTerm server is unavailable."))
        fixture.session.emit(.failed(TerminalSessionFailure(message: "The local Rust server is unavailable.")))
        XCTAssertEqual(fixture.model.terminalNotices[sessionID]?.kind, .error)
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertEqual(fixture.model.terminalNotices[sessionID],
                       TerminalPaneNotice(message: "The local Rust server is unavailable.", kind: .error),
                       "a late reconnecting notice must not replace the failure")
    }
}
