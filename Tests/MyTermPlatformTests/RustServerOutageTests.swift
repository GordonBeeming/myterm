#if DEBUG
import Darwin
import Foundation
import XCTest
import MyTermContinuity
import MyTermCore
@testable import MyTermPlatform

/// A server that is down for longer than any attach window must not leave panes needing a click:
/// they wait for one shared probe and reattach together when the server answers.
@MainActor
final class RustServerOutageTests: XCTestCase {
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

    // MARK: Backend probe

    func testCallersShareOneProbePerTickAndAllResumeOnOneSuccess() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)

        let waiters = (0..<3).map { _ in
            Task { @MainActor in try await backend.waitUntilServerReachable() }
        }
        try await until("all callers are waiting") { backend.waitingCallerCount == 3 }
        try await until("the first probe attempt ran") { server.connects == 1 }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(server.connects, 1, "three callers share a single probe")

        server.bringUp()
        backend.nudgeServerProbe()
        for waiter in waiters { try await waiter.value }
        XCTAssertEqual(server.connects, 2, "one more attempt, and it resolved every caller")
        XCTAssertEqual(backend.waitingCallerCount, 0)
    }

    func testAnyWorkingConnectionResolvesWaiters() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let waiter = Task { @MainActor in try await backend.waitUntilServerReachable() }
        try await until("the caller is waiting") { backend.waitingCallerCount == 1 }
        try await until("the first probe attempt ran") { server.connects == 1 }

        server.bringUp()
        let connection = try await backend.connect(
            LocalRustWorkspaceBackend.Selection(sessionID: UUID(), clientID: UUID()), starting: false)
        connection.disconnect()

        try await waiter.value
        XCTAssertEqual(server.connects, 2, "the waiter resumed without waiting for another probe")
    }

    func testErrorsThatWaitingCannotFixEndTheWaitAndAMissingServerWakesTheAttach() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.server("The server refused this app"))
        let backend = makeBackend(server: server)
        do {
            try await backend.waitUntilServerReachable()
            XCTFail("A refusal does not go away by waiting")
        } catch LocalRustTerminalError.server(let message) {
            XCTAssertEqual(message, "The server refused this app")
        }
        XCTAssertEqual(backend.waitingCallerCount, 0)

        // With no server registered, waiting changes nothing, so a pane that never connected is woken
        // to run its own attach, which starts the server or replaces a lost shell.
        let missing = FakeRustServer(down: LocalRustTerminalError.missingServer)
        let missingBackend = makeBackend(server: missing)
        missingBackend.initialProbeDelay = .milliseconds(10)
        missingBackend.maximumProbeDelay = .milliseconds(10)
        try await missingBackend.waitUntilServerReachable()
        XCTAssertEqual(missing.connects, 1)
        XCTAssertEqual(missingBackend.waitingCallerCount, 0)

        // One that was connected sees the same thing as a restart in progress.
        let restarting = Task { @MainActor in
            try await missingBackend.waitUntilServerReachable(toleratingMissingServer: true)
        }
        try await until("the tolerant caller keeps waiting") { missing.connects >= 4 }
        XCTAssertEqual(missingBackend.waitingCallerCount, 1)
        missing.bringUp()
        try await restarting.value
    }

    func testCancellingEveryCallerStopsTheProbe() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .milliseconds(10)
        backend.maximumProbeDelay = .milliseconds(10)
        let waiter = Task { @MainActor in try await backend.waitUntilServerReachable() }
        try await until("the probe is running") { server.connects >= 2 }

        waiter.cancel()
        do { try await waiter.value; XCTFail("A cancelled wait must not report success") }
        catch is CancellationError {}
        try await until("the waiter is gone") { backend.waitingCallerCount == 0 }
        try await Task.sleep(for: .milliseconds(100))
        let settled = server.connects
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(server.connects, settled, "with nobody waiting, nothing keeps probing")
    }

    // MARK: Panes

    func testPanesPastTheirWindowShareOneProbeAndAllReattachOnceTheServerReturns() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        server.attachSucceeds = true
        let panes = try (0..<3).map { _ in try makePane(backend: backend, saved: true) }
        var attached = [Int]()
        for (index, pane) in panes.enumerated() {
            pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
            pane.session.onEvent = { if case .transportAttached = $0 { attached.append(index) } }
            try pane.session.start()
        }
        try await until("every pane is waiting for the server") {
            panes.allSatisfy { $0.session.rustRecovery?.isWaitingForServer == true }
        }
        try await Task.sleep(for: .milliseconds(200))
        // One attempt per pane for its own window, then a single shared probe.
        XCTAssertEqual(server.connects, panes.count + 1)
        XCTAssertTrue(panes.allSatisfy { $0.session.rustRecovery?.action == .reattach })

        try await until("the probe is pausing") { backend.isProbeSleeping }
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("every pane attached without a click") {
            Set(attached) == Set(panes.indices) && panes.allSatisfy { $0.session.isTransportAttached }
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(attached.count, panes.count, "each pane attached once")
        XCTAssertTrue(panes.allSatisfy { $0.session.rustRecovery?.isWaitingForServer == false })
        XCTAssertEqual(server.connects, 2 * panes.count + 2, "one probe success and one attach per pane, nothing more")
        XCTAssertEqual(server.launches, 0, "a reattach never starts a shell")
        for pane in panes { pane.session.detach() }
    }

    func testReconnectNowWhileWaitingMakesOneAttemptAndStartsNoSecondReattach() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: true)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits and the probe is pausing") {
            pane.session.rustRecovery?.isWaitingForServer == true && server.connects == 2 && backend.isProbeSleeping
        }

        pane.session.performRustRecoveryAction()
        try await until("the nudge made its attempt") { server.connects == 3 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.connects, 3, "Reconnect Now is one probe attempt, not an attach")
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, true)
        XCTAssertEqual(pane.session.rustRecovery?.action, .reattach)
        pane.session.detach()
    }

    func testAServerThatAlwaysDropsTheAttachIsRetriedWithGrowingGapsUpToACap() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.dropsAttach = true
        server.bringUp()
        let backend = makeBackend(server: server)
        let pane = try makePane(backend: backend, saved: true)
        pane.session.automaticReattachInterval = .milliseconds(30)
        pane.session.maximumAutomaticReattachInterval = .milliseconds(120)

        try pane.session.start()
        try await until("enough attempts to see the cap") { server.requestTimes.count >= 8 }
        pane.session.detach()

        // The first request is the pane's own start and the next is the first automatic reattach.
        let times = server.requestTimes
        let gaps = zip(times.dropFirst(), times.dropFirst(2)).map { $1 - $0 }
        XCTAssertGreaterThanOrEqual(gaps[0], 0.030 - 0.002)
        XCTAssertGreaterThanOrEqual(gaps[1], 0.060 - 0.002)
        XCTAssertGreaterThanOrEqual(gaps[2], 0.120 - 0.002)
        XCTAssertGreaterThanOrEqual(gaps[3], 0.120 - 0.002)
        for gap in gaps.dropFirst(3) { XCTAssertLessThan(gap, 0.120 * 3, "the gap stops growing at the cap") }
    }

    func testAWaitingPaneSaysItReconnectsItselfAndAnEndedShellDoesNot() async throws {
        let down = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let waiting = try makePane(backend: makeBackend(server: down), saved: true)
        var waitingMessages = [String]()
        var failures = [String]()
        waiting.session.onEvent = {
            switch $0 {
            case .transportInterrupted(let message): waitingMessages.append(message)
            case .failed(let failure): failures.append(failure.localizedDescription)
            default: break
            }
        }
        try waiting.session.start()
        try await until("the waiting notice") { !waitingMessages.isEmpty }
        XCTAssertEqual(waitingMessages.first, LocalRustTerminalError.serverWaitingMessage)
        XCTAssertTrue(failures.isEmpty, "a waiting pane is interrupted, not ended, so Companion keeps its session")
        waiting.session.detach()

        let ended = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        ended.upReply = (0x83, Data("No live terminal session matches this identifier".utf8))
        ended.bringUp()
        let lost = try makePane(backend: makeBackend(server: ended), saved: true)
        var lostMessages = [String]()
        lost.session.onEvent = { if case .failed(let failure) = $0 { lostMessages.append(failure.localizedDescription) } }
        try lost.session.start()
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(lostMessages.contains(LocalRustTerminalError.serverWaitingMessage))
        XCTAssertEqual(lost.session.rustRecovery?.isWaitingForServer, false)
        lost.session.detach()
    }

    func testASlowStartAfterAMissingServerKeepsTheSavedShellAndWaits() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.missingServer)
        server.startingDownError = LocalRustTerminalError.serviceNotListening("The service did not open its local socket.")
        let backend = makeBackend(server: server)
        let pane = try makePane(backend: backend, saved: true)
        let identifier = try XCTUnwrap(pane.identifier)
        let before = try XCTUnwrap(try backend.selection(paneID: identifier))
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)

        try pane.session.start()
        try await until("the pane waits for the server") { pane.session.rustRecovery?.isWaitingForServer == true }

        XCTAssertEqual(try backend.selection(paneID: identifier), before, "the saved shell is kept, not replaced")
        XCTAssertEqual(server.launches, 0)
        XCTAssertEqual(pane.session.rustRecovery?.action, .reattach)
        pane.session.detach()
    }

    func testALaunchThatNeverReachedTheServerIsRepeatedAfterTheWaitNotReplaced() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)

        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }
        let identifier = try XCTUnwrap(pane.identifier)
        let recorded = try XCTUnwrap(try backend.selection(paneID: identifier))

        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the launch reached the server") { server.launches == 1 }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(server.launches, 1)
        XCTAssertEqual(server.requestTimes.count, 1, "the first request the server saw was the launch, not an attach for a shell it never had")
        XCTAssertEqual(try backend.selection(paneID: identifier), recorded, "the same shell identity carries the launch")
        pane.session.detach()
    }

    func testAProbeCancelledMidConnectCannotWakeItsReplacement() async throws {
        let gate = Gate()
        let calls = Counter()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent("mt-" + UUID().uuidString.prefix(8))
        namespaces.append(namespace)
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in
            if calls.next() == 1 {
                await gate.wait()
                throw LocalRustTerminalError.missingServer
            }
            throw LocalRustTerminalError.frontendUnavailable
        }
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let first = Task { @MainActor in try await backend.waitUntilServerReachable() }
        try await until("the first probe is connecting") { calls.value == 1 }
        first.cancel()
        _ = await first.result
        try await until("the first caller left") { backend.waitingCallerCount == 0 }

        let second = Task { @MainActor in try await backend.waitUntilServerReachable() }
        try await until("the replacement probe paused") { backend.isProbeSleeping }
        gate.open()
        try await Task.sleep(for: .milliseconds(150))

        XCTAssertEqual(backend.waitingCallerCount, 1, "the old connection's answer is not the new probe's")
        XCTAssertTrue(backend.isProbeSleeping)
        second.cancel()
        _ = await second.result
    }

    func testSigningAndOwnershipFailuresEndTheWait() async throws {
        for failure in [SessionHostError.untrustedHost, .untrustedController, .insecureDirectory, .incompatibleVersion] {
            let backend = makeBackend(server: FakeRustServer(down: failure))
            backend.initialProbeDelay = .milliseconds(10)
            backend.maximumProbeDelay = .milliseconds(10)
            var outcome: Result<Void, Error>?
            let waiter = Task { @MainActor in
                do { try await backend.waitUntilServerReachable(); outcome = .success(()) }
                catch { outcome = .failure(error) }
            }
            // A wait that wrongly keeps going would hang, so it is bounded.
            try await until("\(failure) ends the wait") { outcome != nil }
            waiter.cancel()
            guard case .failure(let error as SessionHostError)? = outcome else {
                return XCTFail("\(failure) must be thrown, got \(String(describing: outcome))")
            }
            XCTAssertEqual(error.localizedDescription, failure.localizedDescription)
            XCTAssertEqual(backend.waitingCallerCount, 0)
        }
    }

    func testAPaneWokenByTheProbeMakesOneAttachAttemptEvenWhenTheServerIsStillRestoring() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.upReply = (0x83, Data("Terminal restore is unavailable. Try again shortly.".utf8))
        server.bringUp()
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .milliseconds(10)
        backend.maximumProbeDelay = .milliseconds(10)
        let pane = try makePane(backend: backend, saved: true)
        pane.session.rustAttachmentWindows = (resuming: .milliseconds(400), other: .milliseconds(400))
        pane.session.automaticReattachInterval = .seconds(30)

        try pane.session.start()
        try await until("the pane's own window ended and it waits") {
            pane.session.rustRecovery?.isWaitingForServer == true
        }
        try await Task.sleep(for: .milliseconds(1_000))

        // The window's retries at 0, 50, 150 and 350 ms make at most four requests, and the wake-up
        // adds one. A woken pane that opened a window of its own would add about four more.
        let requests = server.requestTimes.count
        XCTAssertTrue((4...6).contains(requests), "\(requests) requests: one attempt per wake-up, no inner retry window")
        pane.session.detach()
    }

    func testAPaneReleasedWhileWaitingStopsWaiting() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        do {
            let pane = try makePane(backend: backend, saved: true)
            pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
            try pane.session.start()
            try await until("the pane waits") { backend.waitingCallerCount == 1 }
        }
        try await until("the released pane's wait ended") { backend.waitingCallerCount == 0 }
    }

    func testALaunchThatWasSubmittedIsNeverSentAgainEvenAfterTheWindowEndsOnAnOutage() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.bringUp()
        server.diesAfterFirstLaunch = true
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .milliseconds(10)
        backend.maximumProbeDelay = .milliseconds(10)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .milliseconds(300), other: .milliseconds(300))

        try pane.session.start()
        try await until("the pane waits after the launch went out") {
            pane.session.rustRecovery?.isWaitingForServer == true
        }
        server.bringUp()
        try await until("the pane attached again") { server.requestKinds.count >= 2 }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(server.launches, 1, "one shell was asked for, whatever became of the reply")
        XCTAssertEqual(Array(server.requestKinds.prefix(2)), [17, 18], "a launch, then only attaches")
        pane.session.detach()
    }

    func testADisconnectBeforeTheLaunchIsSentKeepsTheLaunchForAfterTheWait() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.bringUp()
        server.dropsNegotiations = 1
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .milliseconds(10)
        backend.maximumProbeDelay = .milliseconds(10)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)

        try pane.session.start()
        try await until("the launch is sent after the wait") { server.requestKinds.count == 1 }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(server.requestKinds, [17], "the launch the pane meant to send, not an attach for a shell it never started")
        XCTAssertEqual(server.launches, 1)
        pane.session.detach()
    }

    func testAPaneClosedWhileItWaitsDoesNotLaunchWhenTheServerReturns() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let namespace = try XCTUnwrap(lastNamespace)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }

        // The close removes the saved shell while the wake-up is on its way.
        try FileManager.default.removeItem(at: namespace.appendingPathComponent(pane.identifier.uuidString + ".json"))
        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the wake-up was handled") { pane.session.rustRecovery?.isWaitingForServer == false }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(server.launches, 0)
        XCTAssertTrue(server.requestKinds.isEmpty, "nothing was sent for a pane that no longer has a saved shell")
        pane.session.detach()
    }

    func testAPaneReleasedDuringItsBackoffGapIsNotKeptAlive() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.dropsAttach = true
        server.bringUp()
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .milliseconds(10)
        backend.maximumProbeDelay = .milliseconds(10)
        weak var released: SwiftTermTerminalSession?
        do {
            let pane = try makePane(backend: backend, saved: true)
            released = pane.session
            pane.session.automaticReattachInterval = .seconds(30)
            try pane.session.start()
            try await until("the first automatic attempt failed and the pane sits out its gap") {
                server.requestKinds.count == 2 && pane.session.rustRecovery?.isWaitingForServer == true
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await until("the pane was released") { released == nil }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.requestKinds.count, 2, "a released pane does not attach after its gap")
    }

    func testALaunchWithdrawnWhileItsConnectionNegotiatesIsNeverSent() async throws {
        let gate = Gate()
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let namespace = try XCTUnwrap(lastNamespace)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }

        server.beforeNegotiationReply = { await gate.wait() }
        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the launch is mid-negotiation") { server.negotiationsStarted == 1 }
        // The close finds nothing running and removes the saved shell while the launch is on its way.
        try FileManager.default.removeItem(at: namespace.appendingPathComponent(pane.identifier.uuidString + ".json"))
        gate.open()
        try await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(server.launches, 0)
        XCTAssertTrue(server.requestKinds.isEmpty, "no launch for a shell the close no longer knows about")
        pane.session.detach()
    }

    func testClosingAPaneCancelsItsWaitBeforeAnyStopRequest() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: true)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits") { backend.waitingCallerCount == 1 }

        await pane.session.waitForPendingRustWorkspaceStart()

        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false)
        try await until("the caller left the probe") { backend.waitingCallerCount == 0 }
        pane.session.detach()
    }

    func testAStopInProgressIsVisibleToTheBackendUntilItEnds() async throws {
        let gate = Gate()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent("mt-" + UUID().uuidString.prefix(8))
        namespaces.append(namespace)
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in
            await gate.wait()
            throw LocalRustTerminalError.missingSession
        }
        let pane = UUID()
        _ = try backend.recordLaunch(paneID: pane, replacing: nil)
        let stop = Task { @MainActor in try await backend.stopExisting(paneID: pane) }
        try await until("the stop began") { backend.isStopping(paneID: pane) }
        gate.open()
        try await stop.value
        XCTAssertFalse(backend.isStopping(paneID: pane))
    }

    func testAFailedCloseSuspendsTheWaitAndTheOriginalLaunchStillRunsOnceWhenTheServerReturns() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }
        let recorded = try XCTUnwrap(try backend.selection(paneID: pane.identifier))

        // The close starts, and cannot reach the server.
        await pane.session.waitForPendingRustWorkspaceStart()
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false, "waiting is suspended while the close runs")
        do {
            try await backend.stopExisting(paneID: pane.identifier)
            XCTFail("the close cannot succeed while the server is down")
        } catch LocalRustTerminalError.frontendUnavailable {}
        pane.session.resumeAutomaticRecoveryAfterFailedStop()
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, true)

        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the original launch reached the server") { server.launches == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.launches, 1)
        XCTAssertEqual(server.requestKinds.count, 1, "the launch, with no attach for a shell that never existed")
        XCTAssertEqual(try backend.selection(paneID: pane.identifier), recorded)
        pane.session.detach()
    }

    func testASuccessfulCloseDoesNotResumeTheWait() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: true)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits") { backend.waitingCallerCount == 1 }

        await pane.session.waitForPendingRustWorkspaceStart()
        try FileManager.default.removeItem(at: try XCTUnwrap(lastNamespace)
            .appendingPathComponent(pane.identifier.uuidString + ".json"))
        pane.session.resumeAutomaticRecoveryAfterFailedStop()

        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false, "its saved shell is gone, so there is nothing to wait for")
        try await until("the suspended caller left the probe") { backend.waitingCallerCount == 0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.waitingCallerCount, 0, "and nothing started waiting again")
        pane.session.detach()
    }

    func testAnUnreadableSelectionBeforeALaunchIsAVisibleFailureNotASilentCancel() async throws {
        let gate = Gate()
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let namespace = try XCTUnwrap(lastNamespace)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        var failures = [String]()
        pane.session.onEvent = { if case .failed(let failure) = $0 { failures.append(failure.localizedDescription) } }
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }
        failures.removeAll()

        server.beforeNegotiationReply = { await gate.wait() }
        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the launch is mid-negotiation") { server.negotiationsStarted == 1 }
        try Data("not a selection".utf8).write(to: namespace.appendingPathComponent(pane.identifier.uuidString + ".json"))
        gate.open()

        try await until("the failure is shown") { !failures.isEmpty }
        XCTAssertEqual(pane.session.rustRecovery?.action, .reattach, "the person is offered a way forward")
        XCTAssertEqual(server.launches, 0)
        pane.session.detach()
    }

    func testACloseThatBeginsDuringTheInitialWindowLeavesNothingWaitingAndAFailedCloseResumesTheLaunch() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .milliseconds(400), other: .milliseconds(400))
        try pane.session.start()
        try await until("the launch is retrying in its window") { server.connects >= 2 && pane.session.isStarting }

        // The close starts now. Its wait for the attach ends with the attach falling into a wait.
        await pane.session.waitForPendingRustWorkspaceStart()
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false, "nothing is live once the close may send")
        try await until("no caller is left on the probe") { backend.waitingCallerCount == 0 }
        let beforeStop = server.connects
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(server.connects, beforeStop, "a suspended pane makes no attempts of its own")

        do {
            try await backend.stopExisting(paneID: pane.identifier)
            XCTFail("the close cannot succeed while the server is down")
        } catch LocalRustTerminalError.frontendUnavailable {}
        pane.session.resumeAutomaticRecoveryAfterFailedStop()
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, true)

        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the launch reached the server") { server.launches == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.launches, 1)
        XCTAssertEqual(server.requestKinds.count, 1)
        pane.session.detach()
    }

    func testReconnectDuringASuspendedCloseDoesNothingAndKeepsTheLaunch() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }
        await pane.session.waitForPendingRustWorkspaceStart()
        let connects = server.connects
        XCTAssertEqual(pane.session.rustRecovery?.isHeldByClose, true, "the button is disabled while the close decides")

        pane.session.performRustRecoveryAction()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.connects, connects, "Reconnect does not start anything while a close is deciding")

        pane.session.resumeAutomaticRecoveryAfterFailedStop()
        XCTAssertEqual(pane.session.rustRecovery?.isHeldByClose, false)
        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the original launch reached the server") { server.launches == 1 }
        XCTAssertEqual(server.requestKinds.count, 1, "the kept launch, not an attach for a shell that never existed")
        pane.session.detach()
    }

    func testALaunchWithdrawnBecauseAStopBeganIsKeptForAFailedStop() async throws {
        let gate = Gate()
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.slowStartFailures = 1_000
        server.upReply = (0x83, Data("Test server declined".utf8))
        let backend = makeBackend(server: server, route: .bundled)
        backend.initialProbeDelay = .seconds(30)
        backend.maximumProbeDelay = .seconds(30)
        let pane = try makePane(backend: backend, saved: false)
        pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
        try pane.session.start()
        try await until("the pane waits with its launch") {
            pane.session.rustRecovery?.isWaitingForServer == true && backend.isProbeSleeping
        }

        let stopGate = Gate()
        server.beforeNegotiationReply = { await gate.wait() }
        server.beforeNonLaunchReply = { await stopGate.wait() }
        server.slowStartFailures = 0
        server.bringUp()
        backend.nudgeServerProbe()
        try await until("the launch is mid-negotiation") { server.negotiationsStarted == 1 }
        // A close begins before the launch is written, and its stop request fails.
        let stop = Task { @MainActor in try? await backend.stopExisting(paneID: pane.identifier) }
        try await until("the stop began") { backend.isStopping(paneID: pane.identifier) }
        gate.open()
        // The launch gives way while the stop is still held, which ends the pane's attach.
        try await until("the launch attempt ended") { !pane.session.isStarting }
        stopGate.open()
        await stop.value
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.launches, 0, "the launch gave way to the stop")

        pane.session.resumeAutomaticRecoveryAfterFailedStop()
        try await until("the kept launch reached the server") { server.launches == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.launches, 1)
        XCTAssertEqual(server.requestKinds.filter { $0 == 17 }.count, 1)
        pane.session.detach()
    }

    func testStopCloseAndDetachCancelTheWait() async throws {
        for ending in ["detach", "terminate"] {
            let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
            let backend = makeBackend(server: server)
            backend.initialProbeDelay = .seconds(30)
            backend.maximumProbeDelay = .seconds(30)
            let pane = try makePane(backend: backend, saved: true)
            pane.session.rustAttachmentWindows = (resuming: .zero, other: .zero)
            try pane.session.start()
            try await until("the pane waits (\(ending))") {
                pane.session.rustRecovery?.isWaitingForServer == true && backend.waitingCallerCount == 1
            }

            if ending == "detach" { pane.session.detach() } else { pane.session.terminate() }

            XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false, ending)
            try await until("the caller left the probe (\(ending))") { backend.waitingCallerCount == 0 }
            try await Task.sleep(for: .milliseconds(100))
            let settled = server.connects
            server.bringUp()
            backend.nudgeServerProbe()
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(server.connects, settled, "an ended pane must not reattach later (\(ending))")
        }
    }

    func testAnEndedShellStaysAManualChoice() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.upReply = (0x83, Data("Terminal session stopped".utf8))
        server.bringUp()
        let backend = makeBackend(server: server)
        let pane = try makePane(backend: backend, saved: true)
        try pane.session.start()

        try await until("the ended shell is reported") { pane.session.rustRecovery?.action == .startNewShell }
        XCTAssertEqual(pane.session.rustRecovery?.isWaitingForServer, false)
        XCTAssertEqual(backend.waitingCallerCount, 0)
        let settled = server.connects
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.connects, settled, "nothing retries a shell that ended")
        XCTAssertEqual(server.launches, 0, "and nothing starts a replacement")
        pane.session.detach()
    }

    func testASlowStartingServerIsRetriedForANewShellWithOneLaunch() async throws {
        let server = FakeRustServer(down: LocalRustTerminalError.frontendUnavailable)
        server.bringUp()
        server.upReply = (0x83, Data("Test server declined".utf8))
        server.slowStartFailures = 2
        let backend = makeBackend(server: server)
        let pane = try makePane(backend: backend, saved: false)
        let declined = expectation(description: "the launch reached the server")
        pane.session.onEvent = { event in
            if case .failed(let failure) = event, failure.localizedDescription == "Test server declined" {
                declined.fulfill()
            }
        }

        try pane.session.start()
        await fulfillment(of: [declined], timeout: 6)

        XCTAssertEqual(server.connects, 3, "two slow starts, then the attempt that got through")
        XCTAssertEqual(server.launches, 1, "no launch reached the server until the socket was open")
        pane.session.detach()
    }

    // MARK: Fixtures

    private struct Pane {
        let session: SwiftTermTerminalSession
        let identifier: UUID
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        private var isOpen = false
        func wait() async {
            await withCheckedContinuation { (waiting: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    continuation = waiting
                    return false
                }
                if resumeNow { waiting.resume() }
            }
        }
        func open() {
            let waiting = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                isOpen = true
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume()
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func next() -> Int { lock.withLock { count += 1; return count } }
    }

    private var namespaces = [URL]()
    private var lastNamespace: URL?

    override func tearDown() async throws {
        for namespace in namespaces { try? FileManager.default.removeItem(at: namespace) }
        namespaces.removeAll()
    }

    private func makeBackend(server: FakeRustServer,
                             route: LocalRustWorkspaceBackend.HandoffRoute? = nil) -> LocalRustWorkspaceBackend {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent("mt-" + UUID().uuidString.prefix(8))
        namespaces.append(namespace)
        lastNamespace = namespace
        return LocalRustWorkspaceBackend(namespace: namespace, newRoute: route) { _, starting in
            try server.connect(starting: starting)
        }
    }

    private func makePane(backend: LocalRustWorkspaceBackend, saved: Bool) throws -> Pane {
        let identifier = UUID()
        if saved {
            _ = try backend.recordLaunch(paneID: identifier, replacing: nil)
        }
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: FileManager.default.temporaryDirectory,
            continuityIdentifier: identifier
        )) as? SwiftTermTerminalSession)
        session.automaticReattachInterval = .milliseconds(10)
        session.maximumReattachJitter = .zero
        return Pane(session: session, identifier: identifier)
    }

    private func until(_ description: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw TerminalSessionFailure(message: "Timed out waiting for \(description).")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Stands in for the local server: refuses until brought up, then answers every first request
/// with a fixed reply, which ends that attach without needing a real shell.
private final class FakeRustServer: @unchecked Sendable {
    private let lock = NSLock()
    private var isUp = false
    private var connectCount = 0
    private var launchCount = 0
    private let downError: Error
    private var slowStarts = 0
    /// What a starting connection meets while the server is down, when that differs from a plain one.
    var startingDownError: Error?
    /// Completes a real attach handshake instead of ending the attach.
    var attachSucceeds = false
    private var peers = [FileHandle]()
    /// Answers the probe, then closes every attach before saying anything.
    var dropsAttach = false
    /// The first launch is counted and then the server goes away, as if the frontend died mid-reply.
    var diesAfterFirstLaunch = false
    /// Connections that vanish while the replay capability is being negotiated.
    var dropsNegotiations = 0
    /// Held at the start of replay negotiation, so a test can change the world mid-connect.
    var beforeNegotiationReply: (@Sendable () async -> Void)?
    /// Held before answering any request that is not a launch, such as a stop's.
    var beforeNonLaunchReply: (@Sendable () async -> Void)?
    private var negotiations = 0
    var negotiationsStarted: Int { lock.withLock { negotiations } }
    private var kinds = [UInt8]()
    var requestKinds: [UInt8] { lock.withLock { kinds } }
    private var times = [TimeInterval]()
    var requestTimes: [TimeInterval] { lock.withLock { times } }
    var upReply: (kind: UInt8, payload: Data) = (0x83, Data("Test server declined".utf8))

    init(down error: Error) { downError = error }

    var connects: Int { lock.withLock { connectCount } }
    var launches: Int { lock.withLock { launchCount } }

    /// Starting attempts that fail the way a server that is slow to open its socket does.
    var slowStartFailures: Int {
        get { lock.withLock { slowStarts } }
        set { lock.withLock { slowStarts = newValue } }
    }

    func bringUp() { lock.withLock { isUp = true } }

    func connect(starting: Bool) throws -> LocalRustTerminalConnection {
        let (up, slow) = lock.withLock { () -> (Bool, Bool) in
            connectCount += 1
            if starting, slowStarts > 0 {
                slowStarts -= 1
                return (isUp, true)
            }
            return (isUp, false)
        }
        if slow { throw LocalRustTerminalError.serviceNotListening("The service did not open its local socket.") }
        guard up else { throw (starting ? startingDownError : nil) ?? downError }

        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw SessionHostError.system("create terminal test socket", errno)
        }
        try SessionHostSocket.configure(descriptors[0])
        try SessionHostSocket.configure(descriptors[1])
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let reply = upReply
        let drops = dropsAttach
        let succeeds = attachSucceeds
        if succeeds { lock.withLock { peers.append(peer) } }
        Task.detached { [self] in
            do {
                var (kind, payload) = try Self.readFrame(peer)
                while kind == 16 {
                    // The replay capability probe a routed pane makes before it asks for anything.
                    lock.withLock { negotiations += 1 }
                    if let hold = beforeNegotiationReply { await hold() }
                    let vanishes = lock.withLock { () -> Bool in
                        guard dropsNegotiations > 0 else { return false }
                        dropsNegotiations -= 1
                        return true
                    }
                    if vanishes { return }
                    try peer.write(contentsOf: Self.frame(0x89, payload: payload))
                    (kind, payload) = try Self.readFrame(peer)
                }
                lock.withLock {
                    times.append(ProcessInfo.processInfo.systemUptime)
                    kinds.append(kind)
                    if Self.launchOpcodes.contains(kind) { launchCount += 1 }
                }
                if diesAfterFirstLaunch, Self.launchOpcodes.contains(kind) {
                    lock.withLock { isUp = false; diesAfterFirstLaunch = false }
                    return
                }
                if drops { return }
                if !Self.launchOpcodes.contains(kind), let hold = beforeNonLaunchReply { await hold() }
                if succeeds {
                    // Ready (this server, a shell), then the controller: this client, connected.
                    try peer.write(contentsOf: Self.frame(0x81, payload: Data([0, 0, 0, 12, 0, 0, 0, 34])))
                    var control = Data(payload.dropFirst(16).prefix(16))
                    control.append(Data([0, 0, 0, 0, 0, 0, 0, 1, 1]))
                    try peer.write(contentsOf: Self.frame(0x84, payload: control))
                    return
                }
                try peer.write(contentsOf: Self.frame(reply.kind, payload: reply.payload))
            } catch {
                // A probe disconnects without ever sending a request, which closes this side.
            }
        }
        return LocalRustTerminalConnection(descriptor: descriptors[0], peerPID: 12)
    }

    /// The launch requests: plain, checkpoint and replay. A resume or an attach is never one.
    private static let launchOpcodes: Set<UInt8> = [5, 11, 17]

    private static func frame(_ kind: UInt8, payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var frame = Data([kind])
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }

    private static func readFrame(_ peer: FileHandle) throws -> (UInt8, Data) {
        func readExactly(_ count: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < count {
                guard let chunk = try peer.read(upToCount: count - bytes.count), !chunk.isEmpty else {
                    throw LocalRustTerminalError.disconnected
                }
                bytes.append(chunk)
            }
            return bytes
        }
        let header = try readExactly(5)
        let count = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        return (header[header.startIndex], try readExactly(count))
    }
}
#endif
