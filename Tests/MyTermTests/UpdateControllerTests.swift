@testable import MyTerm
import Foundation
import MyTermCore
import MyTermUpdating
import XCTest

@MainActor
final class UpdateControllerTests: XCTestCase {
    /// A digest-less beta stays visible as release information but cannot enter the installer.
    func testNativeInstallRejectsBetaWithoutVerifiedDigest() async throws {
        let data = Data("""
        [{"tag_name":"v0.0.119-beta","draft":false,"prerelease":true,
        "html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.0.119-beta",
        "assets":[{"name":"myterm-0.0.119-aarch64.dmg"}]}]
        """.utf8)
        let updater = UpdateController(currentVersion: "0.0.118", releaseChannel: .beta,
            upgradeRoute: .native, defaults: try defaults(), fetch: { _ in data })
        _ = await updater.check()
        await updater.install()
        XCTAssertEqual(updater.installation, .failed("The release changed or its verified download is not ready. Check for updates again."))
    }

    /// An old, uncancellable response must not replace the newly selected channel's result.
    func testChannelSwitchDiscardsLateResponseAndPersistsSelection() async throws {
        let store = try defaults()
        let gate = Gate()
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let stable = releaseJSON(tag: "v0.99")
        let beta = Data("""
        [{"tag_name":"v0.0.123-beta","draft":false,"prerelease":true,
        "html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.0.123-beta",
        "assets":[{"name":"myterm-0.0.123-aarch64.dmg"}]}]
        """.utf8)
        let controller = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .releasePage, defaults: store, fetch: { url in
                if url == UpdateCheck.Channel.stable.endpoint {
                    entered.continuation.yield(())
                    await gate.wait()
                    return stable
                }
                return beta
            })
        let old = Task { await controller.check() }
        var events = entered.stream.makeAsyncIterator()
        _ = await events.next()
        controller.selectChannel(.beta)
        let selected = await controller.check()
        XCTAssertEqual(selected.release?.tag, "v0.0.123-beta")
        await gate.open()
        _ = await old.value
        XCTAssertEqual(controller.status.release?.tag, "v0.0.123-beta")
        XCTAssertEqual(store.string(forKey: "updates.selectedChannel"), "beta")
        let restored = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
                                        upgradeRoute: .releasePage, defaults: store)
        XCTAssertEqual(restored.selectedChannel, .beta)
        XCTAssertEqual(restored.status.release?.tag, "v0.0.123-beta")
    }

    /// Cached release state must retain the verified download descriptor used by Update Now.
    func testVerifiedAssetSurvivesRelaunch() async throws {
        let store = try defaults()
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let json = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        let controller = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .releasePage, defaults: store, fetch: { _ in json })
        _ = await controller.check()
        let restored = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
                                        upgradeRoute: .releasePage, defaults: store)
        XCTAssertEqual(restored.status.release?.asset?.url.absoluteString, url)
        XCTAssertEqual(restored.status.release?.asset?.sha256, hash)
    }

    func testBetaUsesItsOwnEndpointAndNeverRunsTheStableHomebrewUpgrade() async throws {
        let store = try defaults()
        let data = Data("""
        [{"tag_name":"v0.0.12-beta","prerelease":true,"draft":false,
          "html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.0.12-beta",
          "assets":[{"name":"myterm-0.0.12-aarch64.dmg"}]}]
        """.utf8)
        let controller = UpdateController(
            currentVersion: "0.0.11", releaseChannel: .beta,
            upgradeRoute: .homebrew(command: "must never execute"), defaults: store,
            fetch: { url in
                XCTAssertEqual(url, UpdateCheck.Channel.beta.endpoint)
                return data
            },
            runUpgrade: { _, _ in
                XCTFail("Beta must never invoke the stable Homebrew runner")
                return 1
            }
        )
        XCTAssertEqual(controller.upgradeActionTitle, "Open the Release")
        XCTAssertNil(controller.upgradeCommand)
        let result = await controller.check()
        XCTAssertEqual(result.release?.tag, "v0.0.12-beta")
        await controller.install()
        let restored = UpdateController(currentVersion: "0.0.11", releaseChannel: .beta, defaults: store)
        XCTAssertEqual(restored.status.release?.tag, "v0.0.12-beta")
        let stable = UpdateController(currentVersion: "0.0.11", releaseChannel: .stable, defaults: store)
        XCTAssertNil(stable.status.release)
    }

    /// Tag filtering alone cannot protect the poll timestamp or skipped-version preference.
    func testBetaDefaultsDoNotLeakIntoStableChecks() async throws {
        let suite = "UpdateChannelTests.\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            UserDefaults.standard.removePersistentDomain(forName: suite + ".beta-updates")
        }
        let data = Data("""
        [{"tag_name":"v0.0.12-beta","prerelease":true,"draft":false,
          "html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.0.12-beta",
          "assets":[{"name":"myterm-0.0.12-aarch64.dmg"}]}]
        """.utf8)
        let beta = UpdateController(currentVersion: "0.0.11", releaseChannel: .beta,
                                    environment: ["MYTERM_USER_DEFAULTS_SUITE": suite], fetch: { _ in data })
        let result = await beta.check()
        beta.skip(try XCTUnwrap(result.release))
        let stable = UpdateController(currentVersion: "0.0.11", releaseChannel: .stable,
                                      environment: ["MYTERM_USER_DEFAULTS_SUITE": suite])
        XCTAssertNil(stable.lastCheckedAt)
        XCTAssertNil(stable.skippedVersion)
        let restored = UpdateController(currentVersion: "0.0.11", releaseChannel: .beta,
                                        environment: ["MYTERM_USER_DEFAULTS_SUITE": suite])
        XCTAssertEqual(restored.lastCheckedAt, beta.lastCheckedAt)
        XCTAssertEqual(restored.skippedVersion, AppVersion("0.0.12"))
    }

    func testUsualCheckActivatesThePersonalServerWithoutPreparingAnAppRestart() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let json = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        var activated: [String] = []
        let controller = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: try defaults(), fetch: { _ in json },
            serverActivation: { request in
                guard case .download(let release, _) = request else { return nil }
                activated.append(release.tag)
                return "Local server 0.69 activated."
            })
        await controller.checkIfDue()
        XCTAssertEqual(activated, ["v0.69"])
        XCTAssertEqual(controller.serverUpdateStatus, "Local server 0.69 activated.")
        XCTAssertFalse(controller.canRestartAfterUpdate)
    }

    func testFailedPersonalServerUpdateWaitsForExplicitRetry() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let data = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        let prefs = try defaults()
        var attempts: [Bool] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: prefs, now: { clock }, fetch: { _ in data },
            serverActivation: { request in
                guard case .download(_, let automatic) = request else { return nil }
                attempts.append(automatic)
                if automatic { throw MacServerActivationRejection("The verified release failed startup.") }
                return "Local server activated."
            })
        await updater.checkIfDue()
        XCTAssertTrue(updater.canRetryServerUpdate)
        clock += UpdateController.checkInterval + 1
        await updater.checkIfDue()
        XCTAssertEqual(attempts, [true])

        await updater.retryServerUpdate()
        XCTAssertEqual(attempts, [true, false])
        XCTAssertEqual(updater.serverUpdateStatus, "Local server activated.")
    }

    func testTransientServerDownloadRetriesOnTheNextHourlyPoll() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let data = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        let prefs = try defaults()
        var attempts: [Bool] = []
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: prefs, now: { clock }, fetch: { _ in data },
            serverActivation: { request in
                guard case .download(_, let automatic) = request else { return nil }
                attempts.append(automatic)
                if attempts.count == 1 { throw URLError(.timedOut) }
                return "Local server activated."
            })
        await updater.checkIfDue()
        XCTAssertTrue(updater.canRetryServerUpdate)
        clock += 60 * 60 - 1
        await updater.checkIfDue()
        XCTAssertEqual(attempts, [true])

        clock += 2
        await updater.checkIfDue()
        XCTAssertEqual(attempts, [true, true])
        XCTAssertEqual(updater.serverUpdateStatus, "Local server activated.")
    }

    func testSelectingBetaDoesNotAutomaticallySwitchTheRunningServer() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69-beta/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let data = Data("""
        [{"tag_name":"v0.69-beta","prerelease":true,"draft":false,
        "html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69-beta",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}]
        """.utf8)
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: try defaults(), fetch: { _ in data },
            serverActivation: { request in
                if case .download = request { XCTFail("Changing feed selection must not change the running server") }
                return nil
            })
        updater.selectChannel(.beta)
        await updater.checkIfDue()
        XCTAssertEqual(updater.status.release?.tag, "v0.69-beta")
    }

    func testManualServerRestartAndUpdateDoNotInstallOrRestartTheApp() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let data = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        var operations: [String] = []
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: try defaults(), fetch: { _ in data },
            serverActivation: { request in
                switch request {
                case .restart: operations.append("restart")
                case .download(let release, let automatic):
                    XCTAssertFalse(automatic)
                    operations.append(release.tag)
                default: return nil
                }
                return "Local server ready."
            })

        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        await updater.updateLocalServer()

        XCTAssertEqual(operations, ["restart", "v0.69"])
        XCTAssertEqual(updater.serverUpdateStatus, "Local server ready.")
        XCTAssertEqual(updater.installation, .ready)
        XCTAssertFalse(updater.canRestartAfterUpdate)
    }

    // MARK: Server-driven restart

    private func restartController(
        restarter: FakeRestarter?, activation: UpdateController.ServerActivationRunner? = nil,
        reconnectTimeout: Duration = .seconds(5), legacyOwner: FakeLegacyOwner? = nil,
        legacyTimeout: Duration = .seconds(5), legacyQuiet: Duration = .zero,
        clock: RestartClock = .continuous
    ) throws -> UpdateController {
        UpdateController(currentVersion: "0.68", releaseChannel: .stable, upgradeRoute: .releasePage,
            defaults: try defaults(), serverActivation: activation, serverRestarter: restarter,
            legacyOwner: legacyOwner, legacyRestartTimeout: legacyTimeout, legacyQuietPeriod: legacyQuiet,
            restartPollInterval: .milliseconds(10), restartReconnectTimeout: reconnectTimeout,
            restartClock: clock)
    }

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

    func testRestartNeedsConfirmationBeforeAnythingIsSent() async throws {
        let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0)) }
        let updater = try restartController(restarter: restarter)
        XCTAssertTrue(updater.canRestartLocalServer)
        XCTAssertFalse(updater.canManageLocalServer, "a development build wires restart only")

        await updater.confirmLocalServerRestart()
        XCTAssertEqual(restarter.sent, [], "a restart that was never confirmed must not reach the server")

        updater.beginLocalServerRestart()
        XCTAssertEqual(updater.serverRestartPhase, .confirming)
        updater.dismissLocalServerRestartConfirmation()
        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertEqual(restarter.sent, [])
    }

    func testRestartWaitsForBusyAgentsThenFollowsTheServerThroughTheRestart() async throws {
        let restarter = FakeRestarter { action, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 2))
            case 1: return .status(.init(state: .waiting, busy: 1))
            case 2: return .status(.init(state: .restarting, busy: 0))
            default: return .status(.init(state: .none, busy: 0))
            }
        }
        let updater = try restartController(restarter: restarter)
        restarter.observe = { await MainActor.run { updater.serverRestartPhase } }

        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(restarter.sent, [.status, .whenIdle, .status, .status, .status])
        XCTAssertEqual(restarter.observed, [.requesting, .waiting(busy: 2), .waiting(busy: 1), .restarting])
        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertFalse(updater.serverActivationInFlight)
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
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

    func testAnOlderServerFallsBackToRestartingTheFrontend() async throws {
        let restarter = FakeRestarter { _, _ in .unsupported }
        restarter.baseline = .success(.unsupported)
        var requests: [String] = []
        let updater = try restartController(restarter: restarter) { request in
            if case .restart = request { requests.append("restart") }
            return "Local server frontend restarted."
        }
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(restarter.sent, [.status])
        XCTAssertEqual(requests, ["restart"])
        XCTAssertEqual(updater.serverUpdateStatus, "Local server frontend restarted.")
        XCTAssertEqual(updater.serverRestartPhase, .idle)
        XCTAssertFalse(updater.serverActivationInFlight)
    }

    func testAnOlderDevelopmentServerWithNoInstalledFallbackSaysSo() async throws {
        let older = FakeRestarter { _, _ in .unsupported }
        older.baseline = .success(.unsupported)
        let updater = try restartController(restarter: older)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(updater.serverUpdateStatus,
                       "Local server restart: This development server predates restart requests. Rebuild and relaunch it first.")
        XCTAssertFalse(updater.canRetryServerUpdate, "retrying cannot change what the server understands")
    }

    func testAFailedRestartRequestIsReportedAndCanBeRetriedThroughTheConfirmation() async throws {
        struct Refused: LocalizedError { var errorDescription: String? { "Restart request refused" } }
        let restarter = FakeRestarter { _, _ in throw Refused() }
        let updater = try restartController(restarter: restarter) { _ in "unused" }
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: Restart request refused")
        XCTAssertTrue(updater.canRetryServerUpdate)
        await updater.retryServerUpdate()
        XCTAssertEqual(updater.serverRestartPhase, .confirming, "a retry asks again before stopping every shell")
    }

    func testLosingTheServerWhileWaitingIsTheRestartItselfAndTheNewServerEndsIt() async throws {
        struct Gone: Error {}
        let restarter = FakeRestarter { _, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 0))
            case 1, 2: throw Gone()
            default: return .status(.init(state: .none, busy: 0))
            }
        }
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testAServerThatNeverComesBackIsAFailureNotASuccess() async throws {
        struct Gone: LocalizedError { var errorDescription: String? { "disconnected" } }
        let restarter = FakeRestarter { _, call in
            if call == 0 { return .status(.init(state: .restarting, busy: 0)) }
            throw Gone()
        }
        let updater = try restartController(restarter: restarter, reconnectTimeout: .milliseconds(60))
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(updater.serverUpdateStatus,
                       "Local server restart: The local server did not come back after restarting: disconnected")
        XCTAssertEqual(updater.serverRestartPhase, .idle)
    }

    func testAWaitingRestartThatSomeoneElseCancelledIsNotReportedAsRestarted() async throws {
        let restarter = FakeRestarter { _, call in
            call == 0 ? .status(.init(state: .waiting, busy: 1)) : .status(.init(state: .none, busy: 0))
        }
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(updater.serverUpdateStatus, "The restart is no longer pending.")
    }

    func testRestartSucceedsOnlyWhenADifferentOwnerAnswers() async throws {
        let restarter = FakeRestarter { _, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case 1: return .status(.init(state: .restarting, busy: 0, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testTheSameOwnerAnsweringNoneWithAnErrorIsAFailureShowingThatError() async throws {
        let restarter = FakeRestarter { _, call in
            call == 0 ? .status(.init(state: .waiting, busy: 1, ownerPid: 100))
                : .status(.init(state: .none, busy: 0, ownerPid: 100, error: "Could not save your panes."))
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: Could not save your panes.")
    }

    func testTheSameOwnerAnsweringNoneAfterARestartingReplyIsNotASuccess() async throws {
        let restarter = FakeRestarter { _, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 0, ownerPid: 100))
            case 1: return .status(.init(state: .restarting, busy: 0, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 100))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.serverUpdateStatus, "The restart is no longer pending.")
    }

    func testABaselineWithoutAUsableOwnerPidFailsWithoutAnUnscopedRestart() async throws {
        for pid in [nil, 0] as [UInt32?] {
            let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0, ownerPid: 7)) }
            restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: pid)))
            let updater = try restartController(restarter: restarter)
            updater.beginLocalServerRestart()
            await updater.confirmLocalServerRestart()
            XCTAssertEqual(restarter.sent, [.status], "no restart may be requested that is not tied to an owner")
            XCTAssertTrue(updater.serverUpdateStatus?.hasPrefix("Local server restart: The local server did not say which session owner") == true)
        }
    }

    func testALateWaitingReplyCannotBringBackRestartNow() async throws {
        let restarter = FakeRestarter { action, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            case 1: return .status(.init(state: .restarting, busy: 0, ownerPid: 100))
            case 2: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        restarter.observe = { await MainActor.run { updater.serverRestartPhase } }
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(restarter.observed, [.requesting, .waiting(busy: 1), .restarting, .restarting])
    }

    func testATransientPollFailureKeepsWaitingAndOnlyANewOwnerOrExplicitRestartingMovesOn() async throws {
        struct Stalled: Error {}
        let restarter = FakeRestarter { _, call in
            switch call {
            case 0: return .status(.init(state: .waiting, busy: 2, ownerPid: 100))
            case 1: throw Stalled()
            case 2: return .status(.init(state: .waiting, busy: 1, ownerPid: 100))
            default: return .status(.init(state: .none, busy: 0, ownerPid: 200))
            }
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        restarter.observe = { await MainActor.run { updater.serverRestartPhase } }
        restarter.observeReconnecting = { await MainActor.run { updater.serverRestartReconnecting } }
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(restarter.observed, [.requesting, .waiting(busy: 2), .waiting(busy: 2), .waiting(busy: 1)])
        XCTAssertEqual(restarter.observedReconnecting, [false, false, true, false])
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testAFailedBaselineFailsTheAttemptWithoutAskingForARestart() async throws {
        struct Unreachable: LocalizedError { var errorDescription: String? { "The MyTerm server is unavailable." } }
        let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0)) }
        restarter.baseline = .failure(Unreachable())
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        XCTAssertEqual(restarter.sent, [.status], "a restart must not be requested without knowing which owner it is for")
        XCTAssertEqual(updater.serverUpdateStatus, "Local server restart: The MyTerm server is unavailable.")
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

    func testALostAcknowledgementToTheFirstRequestFollowsTheServerInsteadOfFailing() async throws {
        let restarter = FakeRestarter { _, call in
            if call == 0 { throw ServerRestartAcknowledgementLost(underlying: "The local Rust server disconnected.") }
            return .status(.init(state: .none, busy: 0, ownerPid: 200))
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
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

    func testTheFirstRequestNamesTheBaselineOwnerAndAnAlreadyRestartedReplyIsARestart() async throws {
        let restarter = FakeRestarter { _, _ in
            .status(.init(state: .none, busy: 0, ownerPid: 200, error: "The local server already restarted."))
        }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()

        let index = try XCTUnwrap(restarter.sent.firstIndex(of: .whenIdle))
        XCTAssertEqual(restarter.sentOwners[index], 100, "a restart another client finished must not be scheduled again")
        XCTAssertEqual(updater.serverUpdateStatus, "The local server restarted. Panes and agents resume as they reconnect.")
    }

    func testTheServersRegistrationIsMadeCurrentBeforeAnythingIsAsked() async throws {
        let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0, ownerPid: 200)) }
        restarter.baseline = .success(.status(.init(state: .none, busy: 0, ownerPid: 100)))
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(Array(restarter.events.prefix(3)), ["prepare", "status", "whenIdle"])
    }

    func testAFailedPreparationReportsTheErrorAndSendsNothing() async throws {
        struct Rejected: LocalizedError { var errorDescription: String? { "The server helper failed verification." } }
        let restarter = FakeRestarter { _, _ in .status(.init(state: .none, busy: 0)) }
        restarter.prepareResult = .failure(Rejected())
        let updater = try restartController(restarter: restarter)
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(restarter.events, ["prepare"])
        XCTAssertEqual(updater.serverUpdateStatus,
                       "Local server restart: Could not prepare the local server: The server helper failed verification.")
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

    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var stage = 0
        var current: Int {
            get { lock.withLock { stage } }
            set { lock.withLock { stage = newValue } }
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

    func testAReportFromBeforeTheNewServerAnswersCounts() async throws {
        let agent = expectedAgent("checkout", .claude)
        let answers = Script()
        let restarter = FakeRestarter { action, _ in
            if action == .whenIdle { return .status(.init(state: .restarting, busy: 0, ownerPid: 100)) }
            return .status(.init(state: .none, busy: 0, ownerPid: answers.current == 0 ? 100 : 200))
        }
        let updater = try restartController(restarter: restarter)
        updater.restartInventory = { RestartInventory(agents: [agent]) }
        var asked: [Date] = []
        updater.restartEvidence = { asked.append($0); return [] }
        updater.beginLocalServerRestart()
        let before = Date()
        answers.current = 1
        await updater.confirmLocalServerRestart()
        let report = try XCTUnwrap(updater.restartReport)
        let since = try XCTUnwrap(report.evidenceSince)
        XCTAssertGreaterThanOrEqual(since, before)
        XCTAssertLessThan(since, try XCTUnwrap(report.resumingSince))
        XCTAssertEqual(asked.first, since)
        updater.dismissRestartReport()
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

    func testAServerThatNeverComesBackLeavesAResultSayingSo() async throws {
        struct Down: LocalizedError { var errorDescription: String? { "Connection refused." } }
        let restarter = FakeRestarter { action, _ in
            if action == .whenIdle { return .status(.init(state: .restarting, busy: 0, ownerPid: 100)) }
            throw Down()
        }
        let updater = try restartController(restarter: restarter, reconnectTimeout: .milliseconds(40))
        updater.beginLocalServerRestart()
        await updater.confirmLocalServerRestart()
        XCTAssertEqual(updater.restartReport?.headline, "The local server didn’t restart")
        XCTAssertEqual(updater.serverRestartPhase, .idle)
    }

    func testAnInstallFailureStopsShowingOnceANewerReleaseIsFound() async throws {
        let latest = Script()
        let updater = UpdateController(currentVersion: "0.23", upgradeRoute: .homebrew(command: "unused"),
            defaults: try defaults(), environment: [:],
            fetch: { _ in
                let tag = latest.current == 0 ? "v0.24" : "v0.25"
                return Data(#"{"tag_name":"\#(tag)","html_url":"https://example.com/release"}"#.utf8)
            },
            runUpgrade: { _, _ in 1 })
        let first = try await { let status = await updater.check(); return try XCTUnwrap(status.release) }()
        await updater.install()
        guard case .failed = updater.installation(for: first) else { return XCTFail("the install failed") }

        latest.current = 1
        let status = await updater.check()
        let newer = try XCTUnwrap(status.release)
        XCTAssertEqual(newer.version, AppVersion("0.25"))
        XCTAssertEqual(updater.installation(for: newer), .ready)
        XCTAssertEqual(updater.installation, .ready)
    }

    private func expectedAgent(_ name: String, _ agent: AgentIdentity,
                               problem: RestartResumeProblem? = nil) -> RestartExpectedAgent {
        RestartExpectedAgent(tab: RestartTabRef(workspaceID: WorkspaceID(rawValue: UUID()),
            tabID: TabID(rawValue: UUID()), workspaceName: "storefront", tabName: name, serverSession: UUID()),
            agent: agent, problem: problem)
    }

    @MainActor
    private final class Inventory {
        var value: RestartInventory
        init(_ value: RestartInventory) { self.value = value }
    }

    /// Time that only moves when the controller sleeps, so quiet periods do not depend on the machine.
    @MainActor
    private final class VirtualClock {
        private let start = ContinuousClock.now
        private(set) var now: ContinuousClock.Instant
        var onTick: ((Duration) -> Void)?

        init() { now = start }

        var clock: RestartClock {
            RestartClock(now: { self.now }, sleep: { duration in
                try Task.checkCancellation()
                self.now = self.now.advanced(by: duration)
                self.onTick?(self.start.duration(to: self.now))
                await Task.yield()
            })
        }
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

    func testStartupSynchronizationKeepsAnUnresolvedRecoveryRetry() async throws {
        let data = releaseJSON(tag: "v0.68")
        var recoveryAttempts = 0
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: try defaults(), fetch: { _ in data },
            serverActivation: { request in
                guard case .recover = request else { return nil }
                recoveryAttempts += 1
                if recoveryAttempts == 1 { throw CocoaError(.fileReadCorruptFile) }
                return "Local server recovered."
            })

        await updater.confirmedServerStartup(channelChange: nil, previousServer: nil)
        XCTAssertTrue(updater.canRetryServerUpdate)
        await updater.retryServerUpdate()
        XCTAssertEqual(recoveryAttempts, 2)
        XCTAssertEqual(updater.serverUpdateStatus, "Local server recovered.")
        XCTAssertFalse(updater.canRetryServerUpdate)
    }

    func testBusyServerDefersAnEligibleAutomaticReleaseUntilTheNextPoll() async throws {
        let url = "https://github.com/GordonBeeming/myterm/releases/download/v0.69/myterm-0.69-aarch64.dmg"
        let hash = String(repeating: "a", count: 64)
        let data = Data("""
        {"tag_name":"v0.69","html_url":"https://github.com/GordonBeeming/myterm/releases/tag/v0.69",
        "assets":[{"name":"myterm-0.69-aarch64.dmg","browser_download_url":"\(url)","digest":"sha256:\(hash)"}]}
        """.utf8)
        let startup = Gate()
        let entered = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var attempts = 0
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let updater = UpdateController(currentVersion: "0.68", releaseChannel: .stable,
            upgradeRoute: .native, defaults: try defaults(), now: { clock }, fetch: { _ in data },
            serverActivation: { request in
                switch request {
                case .installedAtStartup:
                    entered.continuation.yield(())
                    await startup.wait()
                case .download: attempts += 1
                default: break
                }
                return nil
            })
        let synchronization = Task { await updater.confirmedServerStartup(channelChange: nil, previousServer: nil) }
        var events = entered.stream.makeAsyncIterator()
        _ = await events.next()
        await updater.checkIfDue()
        XCTAssertEqual(attempts, 0)
        await startup.open()
        await synchronization.value
        clock += 60 * 60 + 1
        await updater.checkIfDue()
        XCTAssertEqual(attempts, 1)
    }

    private func defaults() throws -> UserDefaults {
        let suite = "UpdateControllerTests.\(UUID().uuidString)"
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func releaseJSON(tag: String) -> Data {
        Data(
            """
            { "tag_name": "\(tag)", "name": "MyTerm",
              "html_url": "https://github.com/GordonBeeming/myterm/releases/tag/\(tag)" }
            """.utf8
        )
    }

    private func controller(
        currentVersion: String = "0.23",
        latestTag: String = "v0.24",
        route: UpdateController.UpgradeRoute = .homebrew(command: "brew upgrade --cask x"),
        defaults: UserDefaults,
        now: @escaping () -> Date = Date.init,
        fetch: (@Sendable (URL) async throws -> Data)? = nil
    ) -> UpdateController {
        UpdateController(
            channel: .development,
            currentVersion: currentVersion,
            upgradeRoute: route,
            defaults: defaults,
            environment: [:],
            now: now,
            fetch: fetch ?? { [json = releaseJSON(tag: latestTag)] _ in json }
        )
    }

    func testNewerReleaseBecomesAnAvailableStatus() async throws {
        let controller = controller(defaults: try defaults())
        let status = await controller.check()

        XCTAssertEqual(status.release?.version.description, "0.24")
        XCTAssertEqual(controller.status.release?.version.description, "0.24")
    }

    func testMatchingReleaseReportsUpToDate() async throws {
        let controller = controller(latestTag: "v0.23", defaults: try defaults())
        _ = await controller.check()

        XCTAssertEqual(controller.status, .upToDate(AppVersion("0.23")!))
        XCTAssertNil(controller.status.release)
    }

    func testNetworkFailureIsReportedWithoutLosingTheApp() async throws {
        struct Offline: Error, LocalizedError { var errorDescription: String? { "offline" } }
        let controller = controller(defaults: try defaults(), fetch: { _ in throw Offline() })
        _ = await controller.check()

        XCTAssertEqual(controller.status, .failed("offline"))
    }

    func testCheckRecordsTheAttemptEvenWhenItFails() async throws {
        struct Offline: Error {}
        let store = try defaults()
        let stamp = Date(timeIntervalSince1970: 1_000_000)
        let controller = controller(defaults: store, now: { stamp }, fetch: { _ in throw Offline() })
        _ = await controller.check()

        // Without this, an offline app would retry on every single poll.
        XCTAssertEqual(controller.lastCheckedAt, stamp)
        XCTAssertEqual(store.object(forKey: "updates.lastCheckedAt") as? Date, stamp)
    }

    func testAFreshInstallIsDueImmediately() throws {
        XCTAssertTrue(controller(defaults: try defaults()).isDueForCheck)
    }

    func testACheckWithinTheIntervalIsNotDue() async throws {
        let store = try defaults()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let controller = controller(defaults: store, now: { clock })
        _ = await controller.check()

        clock += UpdateController.checkInterval - 60
        XCTAssertFalse(controller.isDueForCheck)

        clock += 120
        XCTAssertTrue(controller.isDueForCheck)
    }

    func testCheckIfDueDoesNothingWhenAutomaticChecksAreOff() async throws {
        let store = try defaults()
        let calls = Counter()
        let controller = controller(defaults: store, fetch: { [json = releaseJSON(tag: "v0.24")] _ in
            await calls.increment()
            return json
        })
        controller.automaticallyChecks = false
        await controller.checkIfDue()

        let callCount = await calls.value
        XCTAssertEqual(callCount, 0)
        XCTAssertEqual(controller.status, .idle)
    }

    func testAutomaticChecksPreferenceSurvivesARestart() throws {
        let store = try defaults()
        controller(defaults: store).automaticallyChecks = false

        XCTAssertFalse(controller(defaults: store).automaticallyChecks)
        XCTAssertTrue(controller(defaults: try defaults()).automaticallyChecks, "defaults to on")
    }

    func testAKnownUpdateStillShowsAfterARelaunch() async throws {
        let store = try defaults()
        _ = await controller(defaults: store).check()

        // A fresh controller over the same defaults stands in for the next launch.
        let relaunched = controller(defaults: store)
        XCTAssertEqual(relaunched.status.release?.version.description, "0.24")
        XCTAssertFalse(relaunched.isDueForCheck, "the badge must not depend on an immediate re-check")
    }

    func testCatchingUpClearsTheRememberedUpdate() async throws {
        let store = try defaults()
        _ = await controller(defaults: store).check()
        // The upgrade happens, so the next check runs from the new version.
        _ = await controller(currentVersion: "0.24", defaults: store).check()

        XCTAssertNil(controller(currentVersion: "0.24", defaults: store).status.release)
    }

    func testARememberedReleaseOlderThanThisBuildIsIgnored() async throws {
        let store = try defaults()
        _ = await controller(defaults: store).check()

        // Installing 0.25 by hand must not leave a stale 0.24 badge behind.
        XCTAssertNil(controller(currentVersion: "0.25", defaults: store).status.release)
    }

    func testASkippedReleaseHidesTheBadgeButStaysKnown() async throws {
        let store = try defaults()
        let controller = controller(defaults: store)
        let checked = await controller.check()
        let release = try XCTUnwrap(checked.release)
        controller.skip(release)

        XCTAssertNil(controller.unskippedRelease)
        XCTAssertEqual(controller.status.release, release, "Check for Updates… still reports it")
        XCTAssertNil(self.controller(defaults: store).unskippedRelease, "the skip survives a relaunch")
    }

    func testANewerReleaseThanTheSkippedOneShowsAgain() async throws {
        let store = try defaults()
        let skipping = controller(defaults: store)
        let checked = await skipping.check()
        skipping.skip(try XCTUnwrap(checked.release))

        let later = controller(latestTag: "v0.25", defaults: store)
        _ = await later.check()
        XCTAssertEqual(later.unskippedRelease?.version.description, "0.25")
    }

    func testOverlappingChecksRunOnceAndAgreeOnTheResult() async throws {
        let calls = Counter()
        let gate = Gate()
        let controller = controller(defaults: try defaults(), fetch: { [json = releaseJSON(tag: "v0.24")] _ in
            await calls.increment()
            await gate.wait()
            return json
        })

        async let first = controller.check()
        async let second = controller.check()
        await gate.open()
        let results = await [first, second]

        let callCount = await calls.value
        XCTAssertEqual(callCount, 1, "the second caller should join the check already running")
        XCTAssertEqual(results[0], results[1])
        XCTAssertEqual(results[0].release?.version.description, "0.24")
    }

    func testHomebrewCopyOffersTheUpgradeCommand() throws {
        let controller = controller(
            route: .homebrew(command: "brew upgrade --cask gordonbeeming/tap/myterm"),
            defaults: try defaults()
        )

        XCTAssertEqual(controller.upgradeCommand, "brew upgrade --cask gordonbeeming/tap/myterm")
        XCTAssertEqual(controller.upgradeActionTitle, "Update Now")
    }

    private func installer(
        version: String = "0.24",
        runner: @escaping UpdateController.UpgradeRunner
    ) throws -> UpdateController {
        UpdateController(
            currentVersion: "0.23",
            upgradeRoute: .homebrew(command: "brew upgrade --cask x"),
            defaults: try defaults(), environment: [:],
            fetch: { [json = releaseJSON(tag: "v0.24")] _ in json },
            runUpgrade: runner, installedVersion: { version }
        )
    }

    func testInstallStreamsOutputAndVerifiesInstalledVersion() async throws {
        let controller = try installer { command, output in
            XCTAssertEqual(command, "brew upgrade --cask x")
            await output(Data("Downloading…\n".utf8))
            await output(Data("Installed\n".utf8))
            return 0
        }
        await controller.check()
        await controller.install()
        XCTAssertEqual(controller.installation, .installed)
        XCTAssertEqual(controller.installationOutput, "Downloading…\nInstalled\n")
    }

    func testFailedInstallKeepsOutputAndCanBeRetried() async throws {
        let calls = Counter()
        let controller = try installer { _, output in
            await calls.increment()
            await output(Data("brew error".utf8))
            return await calls.value == 1 ? 1 : 0
        }
        await controller.check()
        await controller.install()
        guard case .failed = controller.installation else { return XCTFail("Expected failure") }
        XCTAssertEqual(controller.installationOutput, "brew error")
        await controller.install()
        XCTAssertEqual(controller.installation, .installed)
    }

    func testSuccessfulBrewWithAnOldCaskDoesNotOfferRestart() async throws {
        let controller = try installer(version: "0.23") { _, _ in 0 }
        await controller.check()
        await controller.install()
        guard case .failed = controller.installation else { return XCTFail("Old cask must not count as installed") }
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

    func testProcessLaunchFailureIsReported() async throws {
        let controller = try installer { _, _ in throw CocoaError(.executableNotLoadable) }
        await controller.check()
        await controller.install()
        guard case .failed = controller.installation else { return XCTFail("Expected launch failure") }
    }

    func testDialogReleaseCanStillInstallAfterAnotherCheckFails() async throws {
        let calls = Counter()
        let store = try defaults()
        store.set(false, forKey: "updates.automaticChecks")
        let controller = UpdateController(
            currentVersion: "0.23", upgradeRoute: .homebrew(command: "unused"), defaults: store,
            fetch: { [json = releaseJSON(tag: "v0.24")] _ in
                await calls.increment()
                if await calls.value > 1 { throw CocoaError(.fileReadUnknown) }
                return json
            }, runUpgrade: { _, _ in 0 }, installedVersion: { "0.24" }
        )
        await controller.check()
        let dialogRelease = try XCTUnwrap(controller.status.release)
        await controller.check()
        guard case .failed = controller.status else { return XCTFail("Expected check failure") }
        await controller.install(release: dialogRelease)
        XCTAssertEqual(controller.installation, .installed)
    }

    func testANewerReleaseCanInstallBeforeRestartingAnEarlierUpgrade() async throws {
        var diskVersion = "0.24"
        let calls = Counter()
        let controller = UpdateController(
            currentVersion: "0.23", upgradeRoute: .homebrew(command: "unused"), defaults: try defaults(),
            fetch: { [json = releaseJSON(tag: "v0.24")] _ in json },
            runUpgrade: { _, _ in await calls.increment(); return 0 }, installedVersion: { diskVersion }
        )
        await controller.check()
        let first = try XCTUnwrap(controller.status.release)
        await controller.install(release: first)
        let newer = AppRelease(version: try XCTUnwrap(AppVersion("0.25")), tag: "v0.25",
                               releaseURL: try XCTUnwrap(URL(string: "https://example.com/v0.25")))
        XCTAssertEqual(controller.installation(for: first), .installed)
        XCTAssertEqual(controller.installation(for: newer), .ready)
        diskVersion = "0.25"
        await controller.install(release: newer)
        XCTAssertEqual(controller.installation(for: newer), .installed)
        XCTAssertEqual(controller.verifiedInstalledVersion?.description, "0.25")
        let count = await calls.value
        XCTAssertEqual(count, 2)
    }

    func testFailedNewerUpgradeKeepsEarlierUpdateRestartableButVerifiesDiskAgain() async throws {
        var diskVersion = "0.24"
        let calls = Counter()
        let controller = UpdateController(
            currentVersion: "0.23", upgradeRoute: .homebrew(command: "unused"), defaults: try defaults(),
            fetch: { [json = releaseJSON(tag: "v0.24")] _ in json },
            runUpgrade: { _, _ in await calls.increment(); return await calls.value == 1 ? 0 : 1 },
            installedVersion: { diskVersion }
        )
        await controller.check()
        let first = try XCTUnwrap(controller.status.release)
        await controller.install(release: first)
        let newer = AppRelease(version: try XCTUnwrap(AppVersion("0.25")), tag: "v0.25",
                               releaseURL: try XCTUnwrap(URL(string: "https://example.com/v0.25")))
        await controller.install(release: newer)
        XCTAssertEqual(controller.installation(for: first), .installed)
        guard case .failed = controller.installation(for: newer) else { return XCTFail("Expected newer upgrade failure") }
        XCTAssertTrue(controller.canRestartAfterUpdate)
        XCTAssertNoThrow(try controller.validateRestart())
        diskVersion = "0.23"
        XCTAssertThrowsError(try controller.validateRestart())
    }

    func testLongUpdateOutputKeepsOnlyABoundedTail() async throws {
        let controller = try installer { _, output in
            await output(Data(repeating: 65, count: 100_000))
            await output(Data("done".utf8))
            return 0
        }
        await controller.check()
        await controller.install()
        XCTAssertEqual(controller.installationOutput.utf8.count, 65_536)
        XCTAssertTrue(controller.installationOutput.hasSuffix("done"))
    }

    func testHeadlessRunnerCapturesBothStreamsAndExitStatusWithoutATerminal() async throws {
        let buffer = UpgradeOutputBuffer()
        let code = try await UpdateController.runHeadlessUpgrade(
            command: "if [ -t 0 ]; then exit 99; fi; printf stdout; printf stderr >&2; read value; exit 7"
        ) { data in await buffer.append(data) }
        let output = await buffer.text
        XCTAssertEqual(code, 7)
        XCTAssertTrue(output.contains("stdout"))
        XCTAssertTrue(output.contains("stderr"))
    }

    func testHomebrewRouteUsesTheCaskOwningPrefixEvenWhenNativeBrewExists() {
        let route = UpdateController.detectUpgradeRoute(
            bundleURL: URL(fileURLWithPath: "/Applications/myterm.app"),
            fileExists: { ["/usr/local/Caskroom/myterm", "/opt/homebrew/bin/brew"].contains($0) }
        )
        XCTAssertEqual(route, .homebrew(command: "/usr/local/bin/brew upgrade --cask gordonbeeming/tap/myterm"))
    }

    func testNativeHomebrewRouteUsesItsAbsoluteExecutable() {
        let route = UpdateController.detectUpgradeRoute(
            bundleURL: URL(fileURLWithPath: "/Applications/myterm.app"),
            fileExists: { $0 == "/opt/homebrew/Caskroom/myterm" }
        )
        XCTAssertEqual(route, .homebrew(command: "/opt/homebrew/bin/brew upgrade --cask gordonbeeming/tap/myterm"))
    }

    func testNonHomebrewCopyOffersTheReleaseInstead() throws {
        let controller = controller(route: .releasePage, defaults: try defaults())

        XCTAssertNil(controller.upgradeCommand)
        XCTAssertEqual(controller.upgradeActionTitle, "Open the Release")
    }
}

private actor Counter {
    private(set) var value = 0
    func increment() { value += 1 }
}

/// Holds a fetch open so both callers are genuinely in flight at the same time.
private actor Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        let resuming = waiting
        waiting.removeAll()
        for continuation in resuming { continuation.resume() }
    }
}

private actor UpgradeOutputBuffer {
    private var data = Data()
    var text: String { String(decoding: data, as: UTF8.self) }
    func append(_ chunk: Data) { data.append(chunk) }
}

private final class FakeRestarter: ServerRestarting, @unchecked Sendable {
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

private final class FakeLegacyOwner: LegacyOwnerRestarting, @unchecked Sendable {
    private let lock = NSLock()
    private var current: LegacyOwner?
    let replacementPid: UInt32?
    private var retiredOwners: [LegacyOwner] = []
    private var lookupFailures: Int
    private var lookupCount = 0
    private var prepareCount = 0
    var retireError: (any Error)?
    /// Runs while the release is being verified, as a slow verification lets the world change.
    var duringPrepare: (@Sendable () -> Void)?

    init(pid: UInt32?, replacement: UInt32?, lookupFailures: Int = 0) {
        current = pid.map { LegacyOwner(pid: $0, startSeconds: 1_000) }
        replacementPid = replacement
        self.lookupFailures = lookupFailures
    }

    var retired: [UInt32] { lock.withLock { retiredOwners.map(\.pid) } }
    var retiredIdentities: [LegacyOwner] { lock.withLock { retiredOwners } }
    var lookups: Int { lock.withLock { lookupCount } }
    var prepares: Int { lock.withLock { prepareCount } }
    func vanish() { lock.withLock { current = nil } }

    func owner() async throws -> LegacyOwner? {
        struct Unreadable: LocalizedError { var errorDescription: String? { "The process table could not be read." } }
        return try lock.withLock {
            lookupCount += 1
            if lookupFailures > 0 {
                lookupFailures -= 1
                throw Unreadable()
            }
            return current
        }
    }

    func prepareRetirement(of owner: LegacyOwner) async throws -> LegacyRetirement {
        lock.withLock { prepareCount += 1 }
        duringPrepare?()
        return LegacyRetirement { [self] in
            if let retireError { throw retireError }
            lock.withLock {
                retiredOwners.append(owner)
                if let replacementPid { current = LegacyOwner(pid: replacementPid, startSeconds: 2_000) }
            }
        }
    }
}
