import Darwin
import Foundation
import XCTest
@testable import MyTermContinuity
@testable import MyTermPlatform

final class PersistentTerminalRuntimeTests: XCTestCase {
    #if DEBUG
    @MainActor
    func testRustStartupAttachesToTheLiveLegacyHelperWithoutStartingRust() async throws {
        let helper = try Self.helperExecutable()
        let identifier = UUID()
        let otherIdentifier = UUID()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        let otherPath = try PersistentTerminalConnection.socketPath(identifier: otherIdentifier, namespace: namespace)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
        let environment = try PersistentTerminalTestEnvironment.make()
        let hosts = [path, otherPath].map { socket -> Process in
            let host = Process()
            host.executableURL = helper
            host.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
            host.arguments = [socket, "/bin/sh", NSTemporaryDirectory(), "80", "25", "-c", "sleep 20"]
            host.standardOutput = FileHandle.nullDevice
            host.standardError = FileHandle.nullDevice
            return host
        }
        defer {
            for host in hosts where host.isRunning { host.terminate(); host.waitUntilExit() }
            try? FileManager.default.removeItem(at: namespace)
        }
        for host in hosts { try host.run() }
        let deadline = Date().addingTimeInterval(4)
        while ![path, otherPath].allSatisfy({ FileManager.default.fileExists(atPath: $0) }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherPath))

        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { _ in
            throw LocalRustTerminalError.server("Rust launch would replace the live legacy shell")
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory, environment: environment,
            continuityIdentifier: identifier, continuityDirectory: namespace, continuityHelperURL: helper
        )) as? SwiftTermTerminalSession)
        let attached = expectation(description: "the terminal attaches to the legacy helper")
        session.onEvent = { event in
            if case .transportAttached = event { attached.fulfill() }
            if case .runtimeNotice(let message) = event { XCTFail("Unexpected attachment notice: \(message)") }
            if case .failed(let failure) = event { XCTFail(failure.localizedDescription) }
        }
        try session.start()
        await fulfillment(of: [attached], timeout: 8)
        XCTAssertTrue(session.isRunning)
        XCTAssertTrue(session.usesPreviousLocalServer)
        XCTAssertTrue(session.survivesApplicationTermination)
        XCTAssertFalse(session.canAutomaticallyMovePreviousServer(agent: "codex"),
                       "A legacy terminal with an unrelated foreground job must stay on its owner")
        XCTAssertFalse(session.canAutomaticallyMovePreviousServer(agent: nil),
                       "A foreground job is not a shell waiting at its prompt")
        let revision = session.terminalInputRevision
        try session.sendRemoteInput(Data(" ".utf8), generation: session.remoteGeneration)
        XCTAssertEqual(session.terminalInputRevision, revision + 1)
        XCTAssertNil(session.lastTerminalSubmission)
        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        XCTAssertEqual(session.lastTerminalSubmission?.revision, revision + 2)
        try session.sendRemoteInput(Data("draft".utf8), generation: session.remoteGeneration)
        XCTAssertEqual(session.terminalInputRevision, revision + 3)
        XCTAssertEqual(session.lastTerminalSubmission?.revision, revision + 2)
        session.setLegacyMigrationInputFenced(true)
        XCTAssertThrowsError(try session.sendRemoteInput(Data(" ".utf8), generation: session.remoteGeneration))
        XCTAssertEqual(session.terminalInputRevision, revision + 3)
        session.setLegacyMigrationInputFenced(false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        XCTAssertTrue(hosts.allSatisfy(\.isRunning))
        XCTAssertFalse(try engine.hasSavedSelection(paneID: identifier))
        session.detach()
    }

    @MainActor
    func testLegacyShellPromptIsReportedOnlyAfterObservedInput() async throws {
        let helper = try Self.helperExecutable()
        let identifier = UUID()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try SessionHostSocket.prepareDirectory(namespace)
        let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources")
        let environment = try PersistentTerminalTestEnvironment.make().merging([
            "HOME": namespace.path, "ZDOTDIR": resources.appendingPathComponent("zsh").path,
            "MYTERM_ORIGINAL_ZDOTDIR": namespace.path, "MYTERM_RESOURCE_DIR": resources.path,
            "MYTERM_PANE_ID": identifier.uuidString, "TERM": "xterm-256color"
        ]) { _, new in new }
        let host = Process()
        host.executableURL = helper
        host.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        host.arguments = [path, "/bin/zsh", namespace.path, "80", "25", "-di"]
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        defer {
            if host.isRunning { host.terminate(); host.waitUntilExit() }
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
            try? FileManager.default.removeItem(at: namespace)
        }
        let deadline = Date().addingTimeInterval(4)
        while !FileManager.default.fileExists(atPath: path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { _ in
            throw LocalRustTerminalError.server("The existing shell should stay attached")
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: namespace, environment: environment, continuityIdentifier: identifier,
            continuityDirectory: namespace, continuityHelperURL: helper
        )) as? SwiftTermTerminalSession)
        defer { session.detach() }
        let attached = expectation(description: "legacy shell attached")
        var promptRevisions: [UInt64] = []
        var commandsStarted = 0
        session.onEvent = { event in
            if case .transportAttached = event { attached.fulfill() }
            if case .shellPromptReady(let revision) = event { promptRevisions.append(revision) }
            if case .shellCommandStarted = event { commandsStarted += 1 }
            if case .failed(let failure) = event { XCTFail(failure.localizedDescription) }
        }
        try session.start()
        await fulfillment(of: [attached], timeout: 6)
        XCTAssertTrue(promptRevisions.isEmpty)

        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        let promptDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while promptRevisions.isEmpty, ContinuousClock.now < promptDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(promptRevisions, [session.terminalInputRevision])
        XCTAssertTrue(session.canAutomaticallyMovePreviousServer(agent: nil))
        let firstPrompt = session.terminalInputRevision

        try session.sendRemoteInput(
            Data(#"print -z draft-to-keep; printf '%s%s\n' myterm- prompt-completed"#.utf8),
            generation: session.remoteGeneration
        )
        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        let draftDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !session.contentSnapshot(maximumCharacters: 5000).contains("myterm-prompt-completed"),
              ContinuousClock.now < draftDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(session.contentSnapshot(maximumCharacters: 5000).contains("myterm-prompt-completed"))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(promptRevisions, [firstPrompt], "An editor started with a restored draft is not idle")

        try session.sendRemoteInput(Data([0x15]), generation: session.remoteGeneration)
        try session.sendRemoteInput(Data("sleep 0.4".utf8), generation: session.remoteGeneration)
        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        try session.sendRemoteInput(Data("read answer".utf8), generation: session.remoteGeneration)
        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        let queuedDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while commandsStarted < 3, ContinuousClock.now < queuedDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(commandsStarted, 3, "The queued shell builtin must report that it started")
        XCTAssertEqual(promptRevisions, [firstPrompt], "The prompt with queued type-ahead is not idle")

        try session.sendRemoteInput(Data([13]), generation: session.remoteGeneration)
        let cleanDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while promptRevisions.count < 2, ContinuousClock.now < cleanDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(promptRevisions, [firstPrompt, session.terminalInputRevision])
    }

    @MainActor
    func testRustStartupWaitsForLegacyOwnershipAfterSocketIsGone() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let identifier = UUID()
        let socket = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        defer {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: socket).deletingLastPathComponent())
            try? FileManager.default.removeItem(at: namespace)
        }
        var ownership = try SessionHostSocket.acquireOwnership(path: socket + ".lock")
        defer { if ownership >= 0 { close(ownership) } }
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { _ in
            let probe = try SessionHostSocket.acquireOwnership(path: socket + ".lock")
            close(probe)
            throw LocalRustTerminalError.server("Test reached Rust after legacy exit")
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory,
            continuityIdentifier: identifier, continuityDirectory: namespace
        )) as? SwiftTermTerminalSession)
        let reachedRust = expectation(description: "Rust starts after ownership is released")
        session.onEvent = { event in
            if case .failed(let failure) = event, failure.localizedDescription == "Test reached Rust after legacy exit" {
                reachedRust.fulfill()
            }
        }
        try session.start()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(session.isStarting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namespace.appendingPathComponent(identifier.uuidString + ".json").path))
        close(ownership)
        ownership = -1
        await fulfillment(of: [reachedRust], timeout: 6)
    }

    @MainActor
    func testExplicitMoveStartsOnCurrentServerWhileThePreviousHostIsStillExiting() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let identifier = UUID()
        let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        let ownership = try SessionHostSocket.acquireOwnership(path: path + ".lock")
        defer {
            close(ownership)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent())
            try? FileManager.default.removeItem(at: namespace)
        }
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { starting in
            XCTAssertTrue(starting)
            throw LocalRustTerminalError.server("Reached the current server launch")
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory,
            continuityIdentifier: identifier, continuityDirectory: namespace
        )) as? SwiftTermTerminalSession)
        let reachedCurrentServer = expectation(description: "launch on the current server")
        session.onEvent = { event in
            if case .failed(let failure) = event, failure.localizedDescription == "Reached the current server launch" {
                reachedCurrentServer.fulfill()
            }
        }
        try session.startOnCurrentLocalServer()
        await fulfillment(of: [reachedCurrentServer], timeout: 4)
        XCTAssertTrue(try engine.hasSavedSelection(paneID: identifier))
    }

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
    func testRustStartupRecreatesConfirmedLostShellWithItsSavedController() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let identifier = UUID()
        let selection = LocalRustWorkspaceBackend.Selection(sessionID: UUID(), clientID: UUID(), route: .bundled)
        let selectionFile = namespace.appendingPathComponent(identifier.uuidString + ".json")
        try JSONEncoder().encode(selection).write(to: selectionFile)
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: .bundled) { route, starting in
            XCTAssertEqual(route, .bundled)
            if starting { throw LocalRustTerminalError.server("Test reached the new-shell launch") }
            throw LocalRustTerminalError.missingServer
        }
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: namespace,
            continuityIdentifier: identifier
        )) as? SwiftTermTerminalSession)
        let relaunched = expectation(description: "confirmed missing server triggers a new shell")
        session.onEvent = { event in
            if case .failed(let failure) = event, failure.localizedDescription == "Test reached the new-shell launch" {
                relaunched.fulfill()
            }
        }

        try session.start()
        await fulfillment(of: [relaunched], timeout: 6)

        let replacement = try JSONDecoder().decode(LocalRustWorkspaceBackend.Selection.self,
                                                   from: Data(contentsOf: selectionFile))
        XCTAssertNotEqual(replacement.sessionID, selection.sessionID)
        XCTAssertEqual(replacement.clientID, selection.clientID)
        XCTAssertEqual(replacement.route, .bundled)
    }

    @MainActor
    func testRustFrontendOutagePreservesTheSavedSessionDuringRestoreAndStop() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let identifier = UUID()
        let selection = LocalRustWorkspaceBackend.Selection(sessionID: UUID(), clientID: UUID())
        let selectionFile = namespace.appendingPathComponent(identifier.uuidString + ".json")
        try JSONEncoder().encode(selection).write(to: selectionFile)
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { starting in
            XCTAssertFalse(starting)
            throw LocalRustTerminalError.frontendUnavailable
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: namespace, continuityIdentifier: identifier
        )) as? SwiftTermTerminalSession)
        let failed = expectation(description: "frontend outage is presented as retryable")
        session.onEvent = { event in
            if case .transportInterrupted(let message) = event, message == LocalRustTerminalError.serverWaitingMessage {
                failed.fulfill()
            }
            if case .failed(let failure) = event, failure.localizedDescription == LocalRustTerminalError.serverWaitingMessage {
                XCTFail("A pane that waits for its server is not a failed session")
            }
        }

        try session.start()
        await fulfillment(of: [failed], timeout: 6)
        XCTAssertEqual(session.rustRecovery?.action, .reattach)
        do {
            try await engine.stopExisting(paneID: identifier)
            XCTFail("Stop must report that it did not reach the live owner")
        } catch LocalRustTerminalError.frontendUnavailable {
            XCTAssertTrue(try engine.hasSavedSelection(paneID: identifier))
        }
        XCTAssertEqual(try JSONDecoder().decode(LocalRustWorkspaceBackend.Selection.self,
                                                from: Data(contentsOf: selectionFile)), selection)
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

    private final class Outage: @unchecked Sendable {
        private let lock = NSLock()
        private var ongoing = true
        var isOngoing: Bool { lock.withLock { ongoing } }
        func end() { lock.withLock { ongoing = false } }
    }

    @MainActor
    func testAShellLostWhileReconnectingIsReplacedWithoutAClick() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let identifier = UUID()
        let selection = LocalRustWorkspaceBackend.Selection(sessionID: UUID(), clientID: UUID())
        let selectionFile = namespace.appendingPathComponent(identifier.uuidString + ".json")
        try JSONEncoder().encode(selection).write(to: selectionFile)
        let outage = Outage()
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { starting in
            if outage.isOngoing { throw LocalRustTerminalError.frontendUnavailable }
            if starting { throw LocalRustTerminalError.server("Test reached the new-shell launch") }
            throw LocalRustTerminalError.missingServer
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: namespace, continuityIdentifier: identifier
        )) as? SwiftTermTerminalSession)
        let unavailable = expectation(description: "the outage leaves the pane to reattach")
        let relaunched = expectation(description: "the lost shell is replaced without a click")
        session.onEvent = { event in
            switch event {
            case .transportInterrupted(let message) where message == LocalRustTerminalError.serverWaitingMessage:
                unavailable.fulfill()
            case .failed(let failure) where failure.localizedDescription == "Test reached the new-shell launch":
                relaunched.fulfill()
            default:
                break
            }
        }
        try session.start()
        await fulfillment(of: [unavailable], timeout: 6)
        XCTAssertEqual(session.rustRecovery?.action, .reattach)

        // The server is back, and the shell it held is gone: the app starts the replacement itself.
        outage.end()
        session.performRustRecoveryAction()
        await fulfillment(of: [relaunched], timeout: 6)

        let replacement = try JSONDecoder().decode(LocalRustWorkspaceBackend.Selection.self,
                                                   from: Data(contentsOf: selectionFile))
        XCTAssertNotEqual(replacement.sessionID, selection.sessionID)
        XCTAssertEqual(replacement.clientID, selection.clientID)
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

    @MainActor
    func testRustStartupTriesTheSavedShellAndRetryDoesNotReplaceAMissingSelection() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let identifier = UUID()
        let selection = LocalRustWorkspaceBackend.Selection(sessionID: UUID(), clientID: UUID())
        let selectionFile = namespace.appendingPathComponent(identifier.uuidString + ".json")
        try JSONEncoder().encode(selection).write(to: selectionFile)
        let engine = LocalRustWorkspaceTerminalEngine(namespace: namespace) { starting in
            XCTAssertFalse(starting, "Restoring a saved shell must not launch a replacement or start its daemon")
            throw LocalRustTerminalError.server("unsupported hyperlink parameters")
        }
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: namespace, continuityIdentifier: identifier
        )) as? SwiftTermTerminalSession)
        var failure: TerminalSessionFailure?
        let attemptedRestore = expectation(description: "startup tried to reconnect to the saved shell")
        session.onEvent = { event in
            if case .failed(let report) = event {
                failure = report
                if report.localizedDescription == "unsupported hyperlink parameters" {
                    attemptedRestore.fulfill()
                }
            }
        }

        try session.start()
        await fulfillment(of: [attemptedRestore], timeout: 6)
        XCTAssertEqual(session.rustRecovery?.action, .reattach)
        XCTAssertEqual(try JSONDecoder().decode(LocalRustWorkspaceBackend.Selection.self,
                                                from: Data(contentsOf: selectionFile)), selection)
        try FileManager.default.removeItem(at: selectionFile)
        session.performRustRecoveryAction()

        XCTAssertEqual(failure?.localizedDescription, LocalRustTerminalError.missingSession.localizedDescription)
        XCTAssertFalse(session.isStarting)
        XCTAssertFalse(FileManager.default.fileExists(atPath: selectionFile.path))
    }
    #endif

    func testExplicitStopReachesHostWithoutCreatingATerminalView() async throws {
        try await MainActor.run {
            let helper = try Self.helperExecutable()
            let identifier = UUID()
            let namespace = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
            let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
            defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
            let host = Process()
            host.environment = ProcessInfo.processInfo.environment.merging(try PersistentTerminalTestEnvironment.make()) { _, value in value }
            host.executableURL = helper
            host.arguments = [path, "/bin/sh", NSTemporaryDirectory(), "80", "25", "-c", "sleep 20"]
            host.standardOutput = FileHandle.nullDevice; host.standardError = FileHandle.nullDevice
            try host.run()
            defer { if host.isRunning { host.terminate(); host.waitUntilExit() } }
            let startDeadline = Date().addingTimeInterval(3)
            while !FileManager.default.fileExists(atPath: path), Date() < startDeadline { usleep(20_000) }
            XCTAssertTrue(host.isRunning)
            try PersistentTerminalRuntime.stopExisting(identifier: identifier, directory: namespace,
                environment: try PersistentTerminalTestEnvironment.make(), helperURL: helper)
            let stopDeadline = Date().addingTimeInterval(4)
            while host.isRunning, Date() < stopDeadline { usleep(20_000) }
            XCTAssertFalse(host.isRunning)
            // Missing and stale endpoints are harmless; explicit cleanup never starts a shell.
            try PersistentTerminalRuntime.stopExisting(identifier: identifier, directory: namespace,
                environment: try PersistentTerminalTestEnvironment.make(), helperURL: helper)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        }
    }

    @MainActor
    func testExplicitStopWaitsForAnOwnedLegacySocketToBePublished() async throws {
        let helper = try Self.helperExecutable()
        let identifier = UUID()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        let unpublished = try PersistentTerminalConnection.socketPath(identifier: UUID(), namespace: namespace)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
        var ownership = try SessionHostSocket.acquireOwnership(path: path + ".lock")
        defer { if ownership >= 0 { close(ownership) } }
        let environment = try PersistentTerminalTestEnvironment.make()
        let host = Process()
        host.executableURL = helper
        host.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
        host.arguments = [unpublished, "/bin/sh", NSTemporaryDirectory(), "80", "25", "-c", "sleep 20"]
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        defer { if host.isRunning { host.terminate(); host.waitUntilExit() } }
        let publishDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while !FileManager.default.fileExists(atPath: unpublished), ContinuousClock.now < publishDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let stop = Task {
            try await PersistentTerminalRuntime.stopExistingAsync(identifier: identifier, directory: namespace,
                environment: environment, helperURL: helper, waitsForExit: true)
        }
        try await Task.sleep(for: .milliseconds(100))
        try FileManager.default.moveItem(atPath: unpublished, toPath: path)
        let stopDeadline = ContinuousClock.now.advanced(by: .seconds(4))
        while host.isRunning, ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(host.isRunning)
        close(ownership)
        ownership = -1
        try await stop.value
    }

    func testSameUIDImpostorHostCannotSupplyCheckpointOrReceiveStop() async throws {
        try await MainActor.run {
            let helper = try Self.helperExecutable()
            let identifier = UUID()
            let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
            defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
            let environment = try PersistentTerminalTestEnvironment.make()
            try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: namespace) }
            // Prove this context admits the genuine helper before testing rejection; broken
            // fixture authentication must not make the negative case falsely green.
            let trustedID = UUID()
            let trusted = try PersistentTerminalConnection(identifier: trustedID, namespace: namespace,
                shell: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "sleep 20"],
                environment: environment.map { "\($0.key)=\($0.value)" }, directory: namespace,
                columns: 80, rows: 25, helperURL: helper)
            XCTAssertEqual(trusted.attachment.kind, "attached")
            trusted.closeConnection()
            try PersistentTerminalRuntime.stopExisting(identifier: trustedID, directory: namespace,
                environment: environment, helperURL: helper)
            let impostor = Process()
            impostor.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            impostor.arguments = ["python3", "-I", "-c", #"""
import os, pathlib, socket, sys
path = sys.argv[1]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
os.chmod(path, 0o600)
s.listen(2)
s.settimeout(5)
pathlib.Path(path + '.ready').touch()
for index in range(2):
    c, _ = s.accept()
    c.settimeout(5)
    data = c.recv(1)
    pathlib.Path(path + '.received' + str(index)).write_text(data.hex())
    c.close()
"""#, path]
            impostor.standardOutput = FileHandle.nullDevice
            impostor.standardError = FileHandle.nullDevice
            try impostor.run()
            defer { if impostor.isRunning { impostor.terminate(); impostor.waitUntilExit() } }
            let deadline = Date().addingTimeInterval(5)
            while !FileManager.default.fileExists(atPath: path + ".ready"), Date() < deadline { usleep(20_000) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".ready"))
            XCTAssertThrowsError(try PersistentTerminalConnection(identifier: identifier, namespace: namespace,
                shell: URL(fileURLWithPath: "/bin/sh"), arguments: [],
                environment: environment.map { "\($0.key)=\($0.value)" },
                directory: namespace, columns: 80, rows: 25, helperURL: helper)) { error in
                guard case SessionHostError.untrustedHost = error else { return XCTFail("Expected host identity rejection: \(error)") }
            }
            XCTAssertTrue(impostor.isRunning, "Rejecting an impostor must not signal that unrelated process")
            XCTAssertThrowsError(try PersistentTerminalRuntime.stopExisting(identifier: identifier, directory: namespace,
                environment: environment, helperURL: helper)) { error in
                guard case SessionHostError.untrustedHost = error else { return XCTFail("Expected stop identity rejection: \(error)") }
            }
            impostor.waitUntilExit()
            XCTAssertEqual(impostor.terminationStatus, 0)
            for index in 0..<2 {
                XCTAssertEqual(try String(contentsOfFile: path + ".received\(index)", encoding: .utf8), "",
                               "No control command may be sent to an unauthenticated server")
            }
        }
    }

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
    func testStopDrainsUnreadHelperOutputUntilTheOwnedHelperExits() async throws {
        let helper = try Self.helperExecutable()
        let identifier = UUID()
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let path = try PersistentTerminalConnection.socketPath(identifier: identifier, namespace: namespace)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: path).deletingLastPathComponent()) }
        var environment = try PersistentTerminalTestEnvironment.make()
        environment["MYTERM_TEST_DELAY_FIRST_CLIENT_READ"] = "1"
        let host = Process()
        host.executableURL = helper
        host.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
        // Gate output until after the initial checkpoint was read. The marker is written only
        // after output traversed the PTY, while the controller deliberately leaves its socket unread.
        host.arguments = [path, "/bin/sh", namespace.path, "80", "25", "-c",
            #"while [ ! -e go ]; do sleep 0.01; done; /usr/bin/head -c 4096 /dev/zero | /usr/bin/tr '\000' x; touch output-ready; while :; do printf 'more-output\n'; done"#]
        host.standardOutput = FileHandle.nullDevice
        host.standardError = FileHandle.nullDevice
        try host.run()
        defer { if host.isRunning { host.terminate(); host.waitUntilExit() } }
        func waitUntil(_ phase: String, _ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(6))
            while !condition() {
                guard ContinuousClock.now < deadline else { throw TerminalSessionFailure(message: "Stop regression timed out waiting for \(phase)") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        try await waitUntil("helper socket") { FileManager.default.fileExists(atPath: path) }
        let connection = try PersistentTerminalConnection(identifier: identifier, namespace: namespace,
            shell: URL(fileURLWithPath: "/bin/sh"), arguments: [],
            environment: environment.map { "\($0.key)=\($0.value)" }, directory: namespace,
            columns: 80, rows: 25, helperURL: helper)
        try Data().write(to: namespace.appendingPathComponent("go"))
        try await waitUntil("output produced after attachment") { FileManager.default.fileExists(atPath: namespace.appendingPathComponent("output-ready").path) }
        try await connection.stop()
        try await waitUntil("owned helper exit after stop") { !host.isRunning }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), "A stop must be consumed, not discarded by output-side disconnect")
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

    private static func helperExecutable() throws -> URL {
        var directory = Bundle(for: Self.self).bundleURL
        for _ in 0..<6 {
            let candidate = directory.appendingPathComponent("MyTermSessionHost")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
            directory.deleteLastPathComponent()
        }
        throw XCTSkip("The MyTermSessionHost build product is unavailable.")
    }

}
