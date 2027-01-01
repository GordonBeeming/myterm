import Darwin
import Foundation
import XCTest
@testable import MyTermContinuity
@testable import MyTermPlatform

/// What `PersistentTerminalRuntimeTests` and `PersistentTerminalRuntimeOfflineTests` share.
class PersistentTerminalRuntimeTestCase: XCTestCase {
    static func helperExecutable() throws -> URL {
        var directory = Bundle(for: Self.self).bundleURL
        for _ in 0..<6 {
            let candidate = directory.appendingPathComponent("MyTermSessionHost")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            directory.deleteLastPathComponent()
        }
        throw XCTSkip("The MyTermSessionHost build product is unavailable.")
    }
}

final class PersistentTerminalRuntimeTests: PersistentTerminalRuntimeTestCase {
#if DEBUG
    @MainActor
    func testRustStartupCannotReplaceANewerSavedSelection() throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in
            throw LocalRustTerminalError.disconnected
        }
        let pane = UUID()
        let original = try backend.recordLaunch(paneID: pane, replacing: nil)
        let replacement = try backend.recordLaunch(paneID: pane, replacing: original)
        XCTAssertThrowsError(try backend.recordLaunch(paneID: pane, replacing: original)) { error in
            guard case LocalRustTerminalError.controlChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try backend.selection(paneID: pane), replacement)
    }

    @MainActor
    func testClosingAPaneWhileTheServerIsDownRemembersToStopItWhenTheServerReturns() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let pane = UUID()
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in throw LocalRustTerminalError.missingServer }
        let selection = try backend.recordLaunch(paneID: pane, replacing: nil)

        try await backend.stopExisting(paneID: pane)

        XCTAssertNil(try backend.selection(paneID: pane))
        let tombstone = namespace.appendingPathComponent("pending-stops/\(pane.uuidString).json")
        XCTAssertEqual(try JSONDecoder().decode(LocalRustWorkspaceBackend.Selection.self,
                                                from: Data(contentsOf: tombstone)), selection,
                       "a server that restores its saved panes would bring the closed pane back")
        // Still down: the stop stays recorded.
        await backend.completePendingStops()
        XCTAssertTrue(FileManager.default.fileExists(atPath: tombstone.path))
        // The next owner reads this before restoring, so the pane stays closed even if no client
        // reconnects first.
        let marker = namespace.resolvingSymlinksInPath().appendingPathComponent(
            "restore-state/closed/" + withUnsafeBytes(of: selection.sessionID.uuid) {
                $0.map { String(format: "%02x", $0) }.joined()
            })
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTheAppTypesAFallbackResumeOnlyAfterTheServerDeclinesAndThePromptAppears() {
        var either = DeferredResume(command: "claude --resume 'abc'")
        XCTAssertNil(either.take())
        either.serverCannotRun()
        XCTAssertNil(either.take(), "the prompt has not appeared")
        either.shellReady()
        XCTAssertEqual(either.take(), "claude --resume 'abc'")
        XCTAssertNil(either.take(), "once")

        var promptFirst = DeferredResume(command: "x")
        promptFirst.shellReady()
        XCTAssertNil(promptFirst.take(), "the server may still be running it")
        promptFirst.serverCannotRun()
        XCTAssertEqual(promptFirst.take(), "x")
    }

    func testALateCompletionForAnOlderRunDoesNotEraseANewerOne() {
        XCTAssertTrue(SwiftTermTerminalSession.completionStillApplies(
            requestCommand: "claude --resume 'a'", requestRearm: "run-1",
            currentCommand: "claude --resume 'a'", currentRearm: "run-1"))
        XCTAssertFalse(SwiftTermTerminalSession.completionStillApplies(
            requestCommand: "claude --resume 'a'", requestRearm: "run-1",
            currentCommand: "claude --resume 'a'", currentRearm: "run-2"), "the same conversation, a newer run")
        XCTAssertFalse(SwiftTermTerminalSession.completionStillApplies(
            requestCommand: "claude --resume 'a'", requestRearm: "run-1",
            currentCommand: "claude --resume 'b'", currentRearm: "run-3"))
    }

    @MainActor
    func testCloseMarkersGoToTheServerThatOwnsThePane() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let installed = namespace.appendingPathComponent("installed-restore", isDirectory: true)
        let route = LocalRustWorkspaceBackend.HandoffRoute.selected("/tmp/installed.sock")
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: route,
                                                selectedRestoreDirectory: installed) { _, _ in
            throw LocalRustTerminalError.missingServer
        }
        let pane = UUID()
        let selection = try backend.recordLaunch(paneID: pane, replacing: nil)

        try await backend.stopExisting(paneID: pane)

        let name = withUnsafeBytes(of: selection.sessionID.uuid) { $0.map { String(format: "%02x", $0) }.joined() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.appendingPathComponent("closed/" + name).path),
                      "the installed server's owner reads its own directory")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: namespace.appendingPathComponent("restore-state/closed/" + name).path),
            "not the bundled profile's")
    }

    func testAFallbackResumeFollowsTheSavedCommandWhileItWaits() {
        var resume = DeferredResume(command: "claude --resume 'old'")
        resume.serverCannotRun()
        resume.shellReady()
        // The setting went off before it could be typed.
        resume.replace(command: nil)
        XCTAssertNil(resume.take())

        var changed = DeferredResume(command: "claude --resume 'old'")
        changed.replace(command: "claude --resume 'new'")
        changed.serverCannotRun()
        changed.shellReady()
        XCTAssertEqual(changed.take(), "claude --resume 'new'")
    }

    func testCancellingTheSamePendingFallbackShowsItsCurrentCommandWithoutTypingIt() {
        let original = "claude --resume 'abc'"
        let renamed = "claude --resume 'abc' --name 'New title'"
        var resume = DeferredResume(command: original)
        resume.serverCannotRun()
        let notice = resume.cancel(currentCommand: renamed, previousRearm: "run", currentRearm: "run")
        XCTAssertEqual(notice?.split(separator: "\n").last, Substring(renamed))
        resume.shellReady()
        XCTAssertNil(resume.take())

        var replaced = DeferredResume(command: original)
        XCTAssertNil(replaced.cancel(currentCommand: renamed, previousRearm: "run", currentRearm: "new-run"))
        XCTAssertNil(replaced.command)
    }

    func testUnconfirmedFallbackNoticeShowsTheOriginalCommandAndAsksTheUserToCheckFirst() {
        let command = "codex resume 'original-id'"
        let notice = DeferredResume.uncertainNotice(command: command)
        XCTAssertEqual(notice.split(separator: "\n").last, Substring(command))
        XCTAssertTrue(notice.contains("Check whether the agent is already open before running"))
    }

    func testAFallbackResumeIsNotTypedIntoWhatAPersonHasStartedTyping() {
        var late = DeferredResume(command: "claude --resume 'abc'")
        late.shellReady()
        late.userTyped()
        late.serverCannotRun()
        XCTAssertNil(late.take(), "it would land in their input")
        XCTAssertEqual(late.takePreempted(), "claude --resume 'abc'", "it is shown to them instead")
        XCTAssertNil(late.takePreempted())

        var nothingPending = DeferredResume()
        nothingPending.userTyped()
        nothingPending.serverCannotRun()
        XCTAssertNil(nothingPending.takePreempted())
    }

    func testAFallbackResumeIsNeverTypedWhenTheShellIntegrationFailedOrNeverReports() {
        var failed = DeferredResume(command: "x")
        let failure = TerminalSessionFailure(message: "The startup integration is unavailable.")
        failed.block(failure)
        XCTAssertNil(failed.takeBlocked(), "the server may still run the command")
        failed.serverCannotRun()
        failed.shellReady()
        XCTAssertNil(failed.take())
        XCTAssertEqual(failed.takeBlocked()?.command, "x")
        XCTAssertNil(failed.takeBlocked(), "the failure is reported once")

        var silent = DeferredResume(command: "x")
        silent.serverCannotRun()
        XCTAssertNil(silent.take(), "no prompt ever announced, so nothing is typed")
    }

    @MainActor
    func testAResumingPaneWaitsOutAServerThatIsBrieflyMissing() {
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingServer, resuming: true),
                      "a server reloading its own launchd job leaves a gap with no service")
        XCTAssertTrue(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.frontendUnavailable, resuming: true))
    }

    @MainActor
    func testAPaneThatNeverConnectedStillTreatsAMissingServerAsMissing() {
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingServer, resuming: false))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(LocalRustTerminalError.missingSession, resuming: true),
                       "only a missing server is waited out; a missing shell is not")
    }

    func testAReattachUnderTheGraceIsNotWorthANoticeAndASixSecondGapIs() {
        var now = ContinuousClock.now
        var gap = RustReconnectGap(now: { now })

        gap.dropped()
        now = now.advanced(by: .seconds(2))
        XCTAssertFalse(gap.reattached(grace: .seconds(5)))

        gap.dropped()
        now = now.advanced(by: .seconds(6))
        XCTAssertTrue(gap.reattached(grace: .seconds(5)))
    }

    func testARepeatedFailureDoesNotRestartTheGapAndAReattachClearsIt() {
        var now = ContinuousClock.now
        var gap = RustReconnectGap(now: { now })

        XCTAssertTrue(gap.dropped(), "the first drop tells the pane's notice that an outage began")
        now = now.advanced(by: .seconds(4))
        XCTAssertFalse(gap.dropped(), "a retry inside the same outage does not tell it again")
        now = now.advanced(by: .seconds(2))
        XCTAssertTrue(gap.reattached(grace: .seconds(5)), "the outage began at the first drop")
        XCTAssertFalse(gap.reattached(grace: .seconds(5)), "a pane that never dropped has no gap")
        XCTAssertTrue(gap.dropped(), "the next outage is told again")
        XCTAssertEqual(RustReconnectGap.defaultGrace, .seconds(5))
    }

    func testAFreshReattachInsideTheGraceWaitsBeforeShowingItsLabel() {
        var now = ContinuousClock.now
        var gap = RustReconnectGap(now: { now })
        XCTAssertNil(gap.labelDelay(grace: .seconds(5)), "a pane that never dropped shows its label at once")

        // A restart that restores the shell as a new run reattaches fresh, with the outage still recorded.
        gap.dropped()
        now = now.advanced(by: .seconds(2))
        XCTAssertEqual(gap.labelDelay(grace: .seconds(5)), .seconds(3))

        now = now.advanced(by: .seconds(4))
        XCTAssertNil(gap.labelDelay(grace: .seconds(5)), "past the grace the label is shown")
    }

    func testTheGapRuleAppliesToAHardFailureToo() {
        var now = ContinuousClock.now
        var gap = RustReconnectGap(now: { now })
        XCTAssertTrue(gap.isNoticeable(grace: .seconds(5), whenNeverDropped: true), "no recorded drop means no gap to judge")
        XCTAssertFalse(gap.isNoticeable(grace: .seconds(5), whenNeverDropped: false))
        gap.dropped()
        now = now.advanced(by: .seconds(2))
        XCTAssertFalse(gap.isNoticeable(grace: .seconds(5), whenNeverDropped: true))
        now = now.advanced(by: .seconds(4))
        XCTAssertTrue(gap.isNoticeable(grace: .seconds(5), whenNeverDropped: false))
        XCTAssertEqual(gap.elapsed(), .seconds(6))
    }

    func testARestartedShellRunsOnlyTheAgentResumeCommandInItsFolder() {
        let original = TerminalSessionConfiguration(
            workingDirectory: URL(fileURLWithPath: "/tmp/pane", isDirectory: true),
            initialCommand: "npm run dev", environment: ["A": "1"], continuityIdentifier: UUID())
        let agentFolder = URL(fileURLWithPath: "/tmp/agent", isDirectory: true)

        let restarted = original.restarting(running: "claude --resume 'abc'", in: agentFolder)

        XCTAssertEqual(restarted.initialCommand, "claude --resume 'abc'")
        XCTAssertEqual(restarted.workingDirectory, agentFolder.standardizedFileURL)
        XCTAssertEqual(restarted.environment, original.environment)
        XCTAssertEqual(restarted.continuityIdentifier, original.continuityIdentifier)
        XCTAssertNil(original.restarting(running: nil, in: nil).initialCommand,
                     "a pane with no conversation must not repeat the user's own startup command")
        XCTAssertEqual(original.restarting(running: nil, in: nil).workingDirectory, original.workingDirectory)
    }
#endif

    func testStopUsesKnownAttachmentVersionAndRequiresGeneration() throws {
        let generation = UUID()
        for version in [3, 4] {
            var attachment = SessionHostMessage(kind: "attached", generation: generation)
            attachment.version = version
            let request = try PersistentTerminalConnection.stopRequest(forAttachment: JSONEncoder().encode(attachment))
            XCTAssertEqual(request.kind, "stop")
            XCTAssertEqual(request.version, version)
            XCTAssertEqual(request.generation, generation)
            if version == 3 {
                var normalDecoder = SessionHostDecoder()
                XCTAssertThrowsError(try normalDecoder.append(attachment.encoded()),
                                     "Legacy compatibility is restricted to explicit stop, not ordinary terminal attachments")
            }
        }
        for version in [2, 5, 99] {
            var unknown = SessionHostMessage(kind: "attached", generation: generation)
            unknown.version = version
            XCTAssertThrowsError(try PersistentTerminalConnection.stopRequest(forAttachment: JSONEncoder().encode(unknown)))
        }
        XCTAssertThrowsError(try PersistentTerminalConnection.stopRequest(
            forAttachment: JSONEncoder().encode(SessionHostMessage(kind: "attached"))))
        XCTAssertThrowsError(try PersistentTerminalConnection.stopRequest(
            forAttachment: JSONEncoder().encode(SessionHostMessage(kind: "output", generation: generation))))
    }

    @MainActor
    func testClosedPeerIsTransportDisconnectionRatherThanAnIdentityMismatch() throws {
        let verifier = try SessionHostServerAuthentication(environment: PersistentTerminalTestEnvironment.make(),
                                                           helperURL: Self.helperExecutable())
        var pair: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair), 0)
        guard pair[0] >= 0, pair[1] >= 0 else { throw POSIXError(.EIO) }
        defer { close(pair[0]) }
        close(pair[1])
        XCTAssertThrowsError(try verifier.authenticate(pair[0])) { error in
            guard case SessionHostError.disconnected = error else {
                return XCTFail("A vanished peer must remain retryable transport failure: \(error)")
            }
        }
    }

    func testUnconnectedPeerCredentialQueriesAreTransportFailures() throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        defer { close(descriptor) }
        XCTAssertThrowsError(try SessionHostSocket.authenticate(descriptor)) { error in
            guard case SessionHostError.disconnected = error else {
                return XCTFail("Missing peer UID is not a valid UID mismatch: \(error)")
            }
        }
        XCTAssertThrowsError(try SessionHostClientAuthentication.peerAuditToken(descriptor)) { error in
            guard case SessionHostError.disconnected = error else {
                return XCTFail("Missing audit credentials are not a signature mismatch: \(error)")
            }
        }
    }
}
