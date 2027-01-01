@testable import MyTerm
import Foundation
import MyTermCore
import MyTermUpdating
import XCTest

final class FakeRestarter: ServerRestarting, @unchecked Sendable {
    typealias Handler = @Sendable (ServerRestartAction, Int) async throws -> ServerRestartAnswer
    private let lock = NSLock()
    private var requests: [(ServerRestartAction, UInt32?)] = []
    private let handler: Handler
    private var gated = false
    private var baselineServed = false
    private var calls = 0
    /// What the first `status` request, the baseline, answers. It is not counted as a handler call.
    var baseline: Result<ServerRestartAnswer, any Error> = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
    /// Reads the controller's phase at each handler call, so a test can see what it showed then.
    var observe: (@Sendable () async -> UpdateController.ServerRestartPhase)?
    var observeReconnecting: (@Sendable () async -> Bool)?
    private var phases: [UpdateController.ServerRestartPhase] = []
    private var reconnecting: [Bool] = []
    var observed: [UpdateController.ServerRestartPhase] { lock.withLock { phases } }
    var observedReconnecting: [Bool] { lock.withLock { reconnecting } }

    init(_ handler: @escaping Handler) { self.handler = handler }

    var sent: [ServerRestartAction] { lock.withLock { requests.map(\.0) } }
    var sentOwners: [UInt32?] { lock.withLock { requests.map(\.1) } }

    /// Everything the controller did to the server, in order: `prepare` and each request.
    var events: [String] { lock.withLock { log } }
    private var log: [String] = []
    var prepareResult: Result<Void, any Error> = .success(())

    func prepare() async throws {
        lock.withLock { log.append("prepare") }
        try prepareResult.get()
    }

    /// While set, status polls wait, so a test can act between two polls.
    var gateStatus: Bool {
        get { lock.withLock { gated } }
        set { lock.withLock { gated = newValue } }
    }

    func send(_ action: ServerRestartAction, ownerPid: UInt32?) async throws -> ServerRestartAnswer {
        let isBaseline = lock.withLock { () -> Bool in
            requests.append((action, ownerPid))
            log.append(action.rawValue)
            guard action == .status, !baselineServed else { return false }
            baselineServed = true
            return true
        }
        if isBaseline { return try baseline.get() }
        while action == .status, gateStatus { try await Task.sleep(for: .milliseconds(2)) }
        let call = lock.withLock { () -> Int in
            calls += 1
            return calls - 1
        }
        if let phase = await observe?() { lock.withLock { phases.append(phase) } }
        if let flag = await observeReconnecting?() { lock.withLock { reconnecting.append(flag) } }
        return try await handler(action, call)
    }
}

@MainActor
final class UpdateControllerOfflineTests: UpdateControllerTestCase {
    /// An older server answers every restart request as unsupported, until its owner is replaced:
    /// the new one answers the way a current server does.
    private func olderServer(replacedBy owner: FakeLegacyOwner? = nil) -> FakeRestarter {
        let restarter = FakeRestarter { _, _ in
            if let owner, let pid = owner.replacementPid, !owner.retired.isEmpty {
                return .status(.init(state: .none, busy: 0, ownerPid: pid))
            }
            return .unsupported
        }
        restarter.baseline = .success(.unsupported)
        return restarter
    }

    private func legacyAttempt(_ updater: UpdateController) async throws -> Task<Void, Never> {
        updater.beginLocalServerRestart()
        try await waitUntil("the confirmation to finish looking") { !updater.serverRestartProbing }
        return Task { await updater.confirmLocalServerRestart() }
    }

    private func waitUntil(_ description: String, _ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(description)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testRestartNowSendsNowAndTheRestartCompletes() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 3))
            case .now: return .status(.init(state: .restarting, busy: 3))
            default: return .status(.init(state: .none, busy: 0))
            }
        }
        // The server only reports the end of a restart it was asked to start, so hold the polls
        // until Restart Now has been sent.
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 3) }

        await updater.restartLocalServerNow()
        XCTAssertEqual(updater.serverRestartPhase, .restarting)
        restarter.gateStatus = false
        await flow.value

        XCTAssertTrue(restarter.sent.contains(.now))
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testCancelDropsAWaitingRestartAndStopsFollowingIt() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1))
            case .cancel: return .status(.init(state: .none, busy: 1))
            default: return .status(.init(state: .waiting, busy: 1))
            }
        }
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }

        await updater.cancelLocalServerRestart()
        await flow.value

        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertFalse(updater.serverActivationInFlight)
        XCTAssertEqual(updater.serverUpdateStatus, "Restart cancelled. The local server is still running.")
        XCTAssertTrue(restarter.sent.contains(.cancel))
    }

    func testCancelAfterTheRestartBeganDoesNotPretendItStoppedIt() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1))
            case .cancel: return .status(.init(state: .restarting, busy: 0))
            case .status: return .status(.init(state: .none, busy: 0))
            default: return .status(.init(state: .restarting, busy: 0))
            }
        }
        // Hold the poll so the cancel races ahead of the restart, as it can when the last agent finishes.
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }

        await updater.cancelLocalServerRestart()
        XCTAssertEqual(updater.serverRestartPhase, .restarting)
        restarter.gateStatus = false
        await flow.value

        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testRestartNowAndCancelNameTheOwnerThatWasWaitedOn() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now: return .status(.init(state: .restarting, busy: 1, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }
        await updater.restartLocalServerNow()
        restarter.gateStatus = false
        await flow.value

        let nowIndex = try XCTUnwrap(restarter.sent.firstIndex(of: .now))
        XCTAssertEqual(restarter.sentOwners[nowIndex], 100)
    }

    func testRestartNowToAServerThatAlreadyRestartedReportsTheRestart() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now: return .status(.init(state: .none, busy: 0, ownerPid: 200, error: "The local server already restarted."))
            default: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }
        await updater.restartLocalServerNow()
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testCancelToAServerThatAlreadyRestartedReportsTheRestartNotACancellation() async throws {
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .cancel: return .status(.init(state: .none, busy: 0, ownerPid: 200, error: "The local server already restarted."))
            default: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }
        await updater.cancelLocalServerRestart()
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
        let cancelIndex = try XCTUnwrap(restarter.sent.firstIndex(of: .cancel))
        XCTAssertEqual(restarter.sentOwners[cancelIndex], 100)
    }

    func testALostAcknowledgementToRestartNowMeansTheRestartMayHaveBegun() async throws {
        let restarter = FakeRestarter { action, call in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now: throw ServerRestartAcknowledgementLost(underlying: "The local Rust server disconnected.")
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.gateStatus = true
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }
        await updater.restartLocalServerNow()
        XCTAssertEqual(updater.serverRestartPhase, .waiting(busy: 1), "only an answer, not a dropped connection, moves the phase")
        XCTAssertTrue(updater.serverRestartReconnecting)
        restarter.gateStatus = false
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testASecondActionWaitsUntilTheFirstOneHasAnswered() async throws {
        let slowNow = Gate()
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now:
                await slowNow.wait()
                return .status(.init(state: .restarting, busy: 1, ownerPid: 100))
            case .cancel: return .status(.init(state: .none, busy: 1, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }

        let now = Task { await updater.restartLocalServerNow() }
        try await waitUntil("Restart Now in flight") { updater.serverRestartActionInFlight }
        await updater.cancelLocalServerRestart()
        await updater.restartLocalServerNow()
        XCTAssertFalse(restarter.sent.contains(.cancel), "Cancel must not overtake a slower Restart Now")
        XCTAssertEqual(restarter.sent.filter { $0 == .now }.count, 1)

        await slowNow.open()
        await now.value
        XCTAssertFalse(updater.serverRestartActionInFlight)
        restarter.gateStatus = false
        await flow.value
    }

    private final class Instants: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: ContinuousClock.Instant?
        var value: ContinuousClock.Instant? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    func testACancelReplyFromAnEndedAttemptDoesNotCancelTheNextOne() async throws {
        let script = Script()
        let slowCancel = Gate()
        let restarter = FakeRestarter { action, _ in
            switch (action, script.current) {
            case (.cancel, _):
                await slowCancel.wait()
                return .status(.init(state: .none, busy: 0, ownerPid: 100))
            case (.whenIdle, 1): return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case (.status, 1): return .status(.init(state: .none, busy: 0, ownerPid: 200))
            case (_, 2): return .status(.init(state: .waiting, busy: 1, ownerPid: 200))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        script.current = 1
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let first = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the first wait") { updater.serverRestartPhase == .waiting(busy: 1) }
        let cancel = Task { await updater.cancelLocalServerRestart() }
        try await waitUntil("Cancel in flight") { updater.serverRestartActionInFlight }
        restarter.gateStatus = false
        await first.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")

        script.current = 2
        updater.beginLocalServerRestart()
        let second = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the second wait") { updater.serverRestartPhase == .waiting(busy: 1) }
        await slowCancel.open()
        await cancel.value

        XCTAssertEqual(updater.serverRestartPhase, .waiting(busy: 1), "a reply from the ended attempt must not cancel this one")
        XCTAssertTrue(updater.serverActivationInFlight)
        script.current = 3
        await second.value
        XCTAssertEqual(updater.serverUpdateStatus, "The restart is no longer pending.")
    }

    func testALateRestartingReplyAfterTheRestartSucceededDoesNotBringBackTheSpinner() async throws {
        let slowNow = Gate()
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now:
                await slowNow.wait()
                return .status(.init(state: .restarting, busy: 1, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the wait") { updater.serverRestartPhase == .waiting(busy: 1) }
        let now = Task { await updater.restartLocalServerNow() }
        try await waitUntil("Restart Now in flight") { updater.serverRestartActionInFlight }
        restarter.gateStatus = false
        await flow.value

        await slowNow.open()
        await now.value
        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertFalse(updater.serverRestartActionInFlight)
    }

    func testAPollThatWasInFlightWhenRestartNowDecidedTheAttemptDoesNotOverrideIt() async throws {
        let slowPoll = Gate()
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .whenIdle: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case .now: return .status(.init(state: .none, busy: 0, ownerPid: 200, error: "The local server already restarted."))
            default:
                await slowPoll.wait()
                return .status(.init(state: .none, busy: 0, ownerPid: 100))
            }
        }
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("a poll in flight") { restarter.sent.filter { $0 == .status }.count >= 2 }
        await updater.restartLocalServerNow()
        await slowPoll.open()
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testAFailedRestartNowOrCancelIsShownBesideTheWaitAndTheWaitContinues() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "The server refused." } }
        let restarter = FakeRestarter { action, _ in
            switch action {
            case .now, .cancel: throw Refused()
            default: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            }
        }
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the wait") { updater.serverRestartPhase == .waiting(busy: 1) }

        await updater.restartLocalServerNow()
        XCTAssertEqual(updater.serverRestartActionError, "Restart Now failed: The server refused. The restart is still waiting.")
        XCTAssertEqual(updater.serverRestartPhase, .waiting(busy: 1))
        await updater.cancelLocalServerRestart()
        XCTAssertEqual(updater.serverRestartActionError, "Cancel failed: The server refused. The restart is still pending.")
        XCTAssertEqual(updater.serverRestartPhase, .waiting(busy: 1))

        // Interrupting the poll ends the attempt, which keeps the test from leaving it running.
        flow.cancel()
        await flow.value
    }

    // MARK: Legacy session owner

    func testAnOlderOwnerWithAPidTakesTheLegacyPathAndSaysSoInTheConfirmation() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        var frontendRestarts = 0
        let updater = try restartController(restarter: olderServer(replacedBy: owner), activation: { request in
            if case .restart = request { frontendRestarts += 1 }
            return "frontend"
        }, legacyOwner: owner)
        updater.beginLocalServerRestart()
        try await waitUntil("the confirmation to finish looking") { !updater.serverRestartProbing }
        XCTAssertEqual(updater.serverRestartLegacyOwner?.pid, 100, "the confirmation uses the older-release wording")

        await updater.confirmLocalServerRestart()

        XCTAssertEqual(owner.retired, [100])
        XCTAssertEqual(frontendRestarts, 0, "a frontend-only restart would leave the old owner and its priority")
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
        XCTAssertNil(updater.serverRestartLegacyOwner)
    }

    func testTheLegacyRestartWaitsForTheAppsOwnAgentCountBeforeRetiring() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner)
        let blocking = Script()
        blocking.current = 2
        updater.agentBlockingCount = { blocking.current }
        let flow = try await legacyAttempt(updater)

        try await waitUntil("the waiting view") { updater.serverRestartPhase == .waiting(busy: 2) }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(owner.retired, [], "an agent is still working")
        blocking.current = 1
        try await waitUntil("the count to update") { updater.serverRestartPhase == .waiting(busy: 1) }
        blocking.current = 0
        await flow.value

        XCTAssertEqual(owner.retired, [100])
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testRestartNowRetiresTheLegacyOwnerWithoutWaitingForAgents() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let restarter = olderServer(replacedBy: owner)
        let updater = try restartController(restarter: restarter, legacyOwner: owner)
        updater.agentBlockingCount = { 3 }
        let flow = try await legacyAttempt(updater)
        try await waitUntil("the waiting view") { updater.serverRestartPhase == .waiting(busy: 3) }

        await updater.restartLocalServerNow()
        await flow.value

        XCTAssertEqual(owner.retired, [100])
        XCTAssertFalse(restarter.sent.contains(.now), "nothing is asked of a server that cannot be asked")
    }

    func testCancelDuringTheLegacyWaitRetiresNothing() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let restarter = olderServer(replacedBy: owner)
        let updater = try restartController(restarter: restarter, legacyOwner: owner)
        updater.agentBlockingCount = { 1 }
        let flow = try await legacyAttempt(updater)
        try await waitUntil("the waiting view") { updater.serverRestartPhase == .waiting(busy: 1) }

        await updater.cancelLocalServerRestart()
        await flow.value

        XCTAssertEqual(owner.retired, [])
        XCTAssertFalse(restarter.sent.contains(.cancel))
        XCTAssertEqual(updater.serverUpdateStatus, "Restart cancelled. The local server is still running.")
        XCTAssertEqual(updater.serverRestartPhase, .idle)
    }

    func testALegacyOwnerThatNeverChangesIsAFailureAfterTheBoundedWait() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: nil)
        let updater = try restartController(restarter: olderServer(), legacyOwner: owner, legacyTimeout: .milliseconds(80))
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(owner.retired, [100])
        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: The local server did not restart within a minute.")
    }

    func testAFailedRetirementIsReportedAndNothingElseIsAssumed() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "retire-owner exited with 1." } }
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        owner.retireError = Refused()
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner)
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: Could not stop the old local server: retire-owner exited with 1.")
    }

    func testARetirementNamesTheOwnerThatWasWaitedOnByPidAndStartTime() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner)
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(owner.retiredIdentities, [LegacyOwner(pid: 100, startSeconds: 1_000)])
    }

    func testAnOwnerFoundAfterAnInconclusiveLookUpIsConfirmedAgainWithTheRightWording() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200, lookupFailures: 1)
        var frontendRestarts = 0
        let updater = try restartController(restarter: olderServer(replacedBy: owner), activation: { request in
            if case .restart = request { frontendRestarts += 1 }
            return "frontend"
        }, legacyOwner: owner)
        let first = try await legacyAttempt(updater)
        XCTAssertNil(updater.serverRestartLegacyOwner, "the confirmation showed the usual wording")
        await first.value

        XCTAssertEqual(updater.serverRestartPhase, .confirming, "consent to other wording does not cover retiring an owner")
        XCTAssertEqual(updater.serverRestartLegacyOwner?.pid, 100)
        XCTAssertEqual(owner.retired, [], "nothing is stopped before the person agrees to the legacy wording")
        XCTAssertFalse(updater.serverActivationInFlight)

        await updater.confirmLocalServerRestart()
        XCTAssertEqual(owner.retired, [100])
        XCTAssertEqual(frontendRestarts, 0)
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testAFreshLookUpThatFindsNoOwnerStillFallsBackToTheFrontendRestartAfterALegacyConfirmation() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        var frontendRestarts = 0
        let updater = try restartController(restarter: olderServer(replacedBy: owner), activation: { request in
            if case .restart = request { frontendRestarts += 1 }
            return "frontend restarted"
        }, legacyOwner: owner)
        updater.beginLocalServerRestart()
        try await waitUntil("the look") { !updater.serverRestartProbing }
        XCTAssertEqual(updater.serverRestartLegacyOwner?.pid, 100)
        owner.vanish()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(frontendRestarts, 1)
        XCTAssertEqual(owner.retired, [])
    }

    func testADiscoveryThatKeepsFailingFailsTheAttemptInsteadOfFallingBack() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200, lookupFailures: 2)
        var frontendRestarts = 0
        let updater = try restartController(restarter: olderServer(replacedBy: owner), activation: { request in
            if case .restart = request { frontendRestarts += 1 }
            return "frontend"
        }, legacyOwner: owner)
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(frontendRestarts, 0, "only a look that succeeds and finds no owner may fall back")
        XCTAssertEqual(updater.serverUpdateStatus,
                       "Local server restart: Could not find the local server's session owner: The process table could not be read.")
    }

    func testAnIdleCountMustHoldForTheQuietPeriodBeforeTheOwnerIsRetired() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let time = VirtualClock()
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner,
                                            legacyQuiet: .milliseconds(150), clock: time.clock)
        let samples = Script()
        updater.agentBlockingCount = { samples.current }
        var retiredAt: Duration?
        time.onTick = { elapsed in
            if elapsed == .milliseconds(60) { samples.current = 1 }
            if elapsed == .milliseconds(120) { samples.current = 0 }
            if retiredAt == nil, !owner.retired.isEmpty { retiredAt = elapsed }
        }
        let flow = try await legacyAttempt(updater)
        await flow.value

        XCTAssertEqual(owner.retired, [100])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(retiredAt), .milliseconds(270),
                                    "a busy sample restarts the quiet period")
    }

    func testABlipBetweenPollsRestartsTheQuietPeriod() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let time = VirtualClock()
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner,
                                            legacyQuiet: .milliseconds(150), clock: time.clock)
        let lastBlocker = Instants()
        updater.agentBlockingCount = { 0 }
        updater.blockerChangedAt = { lastBlocker.value }
        var retiredAt: Duration?
        time.onTick = { elapsed in
            if elapsed == .milliseconds(100) { lastBlocker.value = time.now }
            if retiredAt == nil, !owner.retired.isEmpty { retiredAt = elapsed }
        }
        let flow = try await legacyAttempt(updater)
        await flow.value

        XCTAssertEqual(owner.retired, [100])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(retiredAt), .milliseconds(250),
                                    "an agent that was busy between two samples still restarts the wait")
    }

    // MARK: Restart report

    func testARestartWaitsNamesTheBlockerThenReportsTheAgentThatDidNotComeBack() async throws {
        let present = expectedAgent("checkout", .claude)
        let lost = expectedAgent("prototype", .codex, problem: .noSavedSession)
        let session = try XCTUnwrap(present.tab.serverSession)
        let script = Script()
        let restarter = FakeRestarter { action, _ in
            if action == .whenIdle || script.current == 0 {
                return .status(.init(state: .waiting, busy: 1, ownerPid: 100, agents: [
                    ServerRestartAgent(session: session, activity: .working, forSeconds: 240,
                                       quietSeconds: 1, resumable: true),
                ]))
            }
            return .status(.init(state: .none, busy: 0, ownerPid: 200, resumes: script.current == 1
                ? [ServerRestartResume(session: session, state: .resuming)]
                : [ServerRestartResume(session: session, state: .back)]))
        }
        let updater = try restartController(restarter: restarter)
        let inventory = Inventory(RestartInventory(agents: [present, lost]))
        updater.restartInventory = { inventory.value }
        var announced: [String] = []
        updater.restartFinishedWithProblems = { announced.append($0.headline) }

        updater.beginLocalServerRestart()
        XCTAssertEqual(updater.restartPreview.agents.filter { $0.problem != nil }.count, 1)
        await Task.yield()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the named blocker") { updater.restartReport?.blockerRows.count == 1 }
        script.current = 1
        await flow.value

        try await waitUntil("the resume") { updater.serverRestartPhase == .resuming }
        XCTAssertFalse(updater.serverActivationInFlight, "following agents never blocks updates")
        XCTAssertEqual(updater.restartReport?.headline, "0 of 2 agents back")
        // The shells are gone, so what the app sees now must not shrink the list.
        inventory.value = RestartInventory()
        script.current = 2
        try await waitUntil("the result") { updater.restartReport?.isFinished == true }

        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertEqual(updater.restartReport?.headline, "1 of 2 agents are back")
        XCTAssertEqual(announced, ["1 of 2 agents are back"])
        updater.dismissRestartReport()
        XCTAssertNil(updater.restartReport)
    }

    func testAnOlderNewOwnerWithNoListIsFollowedThroughTheAppsHookReports() async throws {
        let agent = expectedAgent("checkout", .claude)
        let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0, ownerPid: 200)) }
        let updater = try restartController(restarter: restarter)
        updater.restartInventory = { RestartInventory(agents: [agent]) }
        let reported = Script()
        updater.restartEvidence = { _ in reported.current == 1 ? [agent.tab.tabID] : [] }
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.serverRestartPhase, .resuming)
        reported.current = 1
        try await waitUntil("the hook report") { updater.restartReport?.isFinished == true }
        XCTAssertEqual(updater.restartReport?.headline, "1 agent is back")
    }

    func testAnOldResultIsReplacedByTheNextRestartAndACancelledOneLeavesNothing() async throws {
        let restarter = FakeRestarter { action, _ in
            action == .cancel ? .status(.init(state: .none, busy: 0, ownerPid: 100))
                : .status(.init(state: .waiting, busy: 1, ownerPid: 100))
        }
        let updater = try restartController(restarter: restarter)
        updater.restartInventory = { [agent = expectedAgent("checkout", .claude)] in RestartInventory(agents: [agent]) }
        updater.beginLocalServerRestart()
        let flow = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the wait") { updater.serverRestartPhase == .waiting(busy: 1) }
        await updater.cancelLocalServerRestart()
        await flow.value
        XCTAssertNil(updater.restartReport)
    }

    @MainActor
    private final class Inventory {
        var value: RestartInventory
        init(_ value: RestartInventory) { self.value = value }
    }

    func testABlockerThatAppearsWhileTheReleaseIsBeingPreparedReturnsToTheWait() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner,
                                            legacyQuiet: .milliseconds(40))
        let count = Script()
        let appeared = Script()
        updater.agentBlockingCount = { count.current }
        owner.duringPrepare = {
            if appeared.current == 0 {
                appeared.current = 1
                count.current = 1
            }
        }
        let flow = try await legacyAttempt(updater)

        try await waitUntil("the wait to resume") { updater.serverRestartPhase == .waiting(busy: 1) }
        XCTAssertEqual(owner.retired, [], "the owner is not stopped on a readiness check that is out of date")
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(owner.retired, [])
        count.current = 0
        await flow.value
        XCTAssertEqual(owner.retired, [100])
        XCTAssertEqual(owner.prepares, 1, "the prepared command is kept for the next attempt to stop")
    }

    func testRestartNowStillExecutesAfterPreparationWhateverAppearedMeanwhile() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let updater = try restartController(restarter: olderServer(replacedBy: owner), legacyOwner: owner)
        updater.agentBlockingCount = { 2 }
        let flow = try await legacyAttempt(updater)
        try await waitUntil("the wait") { updater.serverRestartPhase == .waiting(busy: 2) }
        await updater.restartLocalServerNow()
        await flow.value
        XCTAssertEqual(owner.retired, [100])
    }

    func testANewOwnerIsNotSuccessUntilThePublicSocketAnswersAsIt() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let answering = Script()
        let restarter = FakeRestarter { _, _ in
            answering.current == 0 ? .unsupported : .status(.init(state: .none, busy: 0, ownerPid: 200))
        }
        restarter.baseline = .success(.unsupported)
        let updater = try restartController(restarter: restarter, legacyOwner: owner)
        let flow = try await legacyAttempt(updater)

        try await waitUntil("the old owner to be retired") { !owner.retired.isEmpty }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(updater.serverRestartPhase, .restarting, "a running owner behind a silent socket is not a restarted server")
        answering.current = 1
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testAnOwnerThatBecomesUsableAfterTheDeadlineIsATimeout() async throws {
        let owner = FakeLegacyOwner(pid: 100, replacement: 200)
        let restarter = FakeRestarter { _, _ in
            guard !owner.retired.isEmpty else { return .unsupported }
            try await Task.sleep(for: .milliseconds(150))
            return .status(.init(state: .none, busy: 0, ownerPid: 200))
        }
        restarter.baseline = .success(.unsupported)
        let updater = try restartController(restarter: restarter, legacyOwner: owner, legacyTimeout: .milliseconds(60))
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: The local server did not restart within a minute.")
    }

    func testAnOlderServerWithNoKnownOwnerFallsBackToTheFrontendRestart() async throws {
        let owner = FakeLegacyOwner(pid: nil, replacement: nil)
        var frontendRestarts = 0
        let updater = try restartController(restarter: olderServer(), activation: { request in
            if case .restart = request { frontendRestarts += 1 }
            return "frontend restarted"
        }, legacyOwner: owner)
        let flow = try await legacyAttempt(updater)
        await flow.value
        XCTAssertEqual(frontendRestarts, 1)
        XCTAssertEqual(owner.retired, [])
        XCTAssertEqual(updater.serverUpdateStatus, "frontend restarted")
    }

    func testADoubleClickSendsOneRequest() async throws {
        let restarter = FakeRestarter { _, call in
            call == 0 ? .status(.init(state: .waiting, busy: 1)) : .status(.init(state: .none, busy: 0))
        }
        restarter.gateStatus = true
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        let first = Task { await updater.confirmLocalServerRestart() }
        try await waitUntil("the waiting state") { updater.serverRestartPhase == .waiting(busy: 1) }

        await updater.confirmLocalServerRestart()
        updater.beginLocalServerRestart()
        XCTAssertEqual(updater.serverRestartPhase, .waiting(busy: 1), "a second request must not reopen the confirmation")
        XCTAssertFalse(updater.canRestartLocalServer)
        restarter.gateStatus = false
        await first.value

        XCTAssertEqual(restarter.sent.filter { $0 == .whenIdle }.count, 1)
    }

    func testConcurrentInstallAndReinstallDoNotRunBrewTwice() async throws {
        let calls = Counter()
        let gate = Gate()
        let controller = try installer { _, _ in
            await calls.increment()
            await gate.wait()
            return 0
        }
        await controller.check()
        let first = Task { await controller.install() }
        while controller.installation != .running { await Task.yield() }
        await controller.install()
        await gate.open()
        await first.value
        await controller.install()
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }
}
