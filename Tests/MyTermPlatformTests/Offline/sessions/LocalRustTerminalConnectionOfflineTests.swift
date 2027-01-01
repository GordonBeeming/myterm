#if DEBUG
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import XCTest
@testable import MyTermPlatform

@MainActor
final class LocalRustTerminalConnectionOfflineTests: LocalRustTerminalConnectionTestCase {
    private static func until(_ condition: String, body: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !body() {
            guard ContinuousClock.now < deadline else {
                XCTFail("Timed out waiting for \(condition)")
                throw LocalRustTerminalError.disconnected
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testReattachmentReceivesOutputInOrderThroughAStalledReader() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let id = try XCTUnwrap(UUID(uuidString: "D04FCE90-76FD-4C6B-AEE7-F00000000001"))
        try connection.begin(id: id, starting: false)
        let request = try XCTUnwrap(peer.read(upToCount: 21))
        XCTAssertEqual(request, Data([
            2, 0, 0, 0, 16,
            0xD0, 0x4F, 0xCE, 0x90, 0x76, 0xFD, 0x4C, 0x6B,
            0xAE, 0xE7, 0xF0, 0, 0, 0, 0, 1,
        ]))

        let writer = Task.detached {
            try peer.write(contentsOf: Self.frame(0x81, payload: Data([0, 0, 0, 12, 0, 0, 0, 34])))
            for value in UInt8(0)..<128 {
                try peer.write(contentsOf: Self.frame(0x82, payload: Data(repeating: value, count: 8_192)))
            }
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Shell finished".utf8)))
        }
        guard case let .ready(serverPID, shellPID) = try await connection.nextEvent(expectingReady: true) else {
            return XCTFail("The reattach reply did not identify the two processes")
        }
        XCTAssertEqual(serverPID, 12)
        XCTAssertEqual(shellPID, 34)
        // Give the producer time to outrun a reader that eagerly queues every reply.
        try await Task.sleep(for: .milliseconds(100))
        for value in UInt8(0)..<128 {
            guard case let .output(output) = try await connection.nextEvent(expectingReady: false) else {
                return XCTFail("Terminal output was interrupted")
            }
            XCTAssertEqual(output, Data(repeating: value, count: 8_192))
        }
        do {
            _ = try await connection.nextEvent(expectingReady: false)
            XCTFail("An ended shell should surface its terminal status")
        } catch LocalRustTerminalError.server(let message) {
            XCTAssertEqual(message, "Shell finished")
        }
        try await writer.value
    }

    // MARK: Input coalescing

    /// `_IOR('f', 127, int)` from <sys/filio.h>.
    private nonisolated static let bytesAvailableRequest: UInt = 0x4004_667F

    /// Keeps the connection's writer blocked inside one large frame so later input has to queue.
    private func stallWriter(_ connection: LocalRustTerminalConnection, peer: FileHandle,
                             bytes: Int = 1_048_576) -> [UInt8] {
        let blocker = (0..<bytes).map { UInt8(truncatingIfNeeded: $0 % 241) }
        XCTAssertTrue(connection.sendInput(blocker[...]))
        // The writer must own the blocker batch before later input arrives, or that input joins it.
        // Bytes reaching the peer prove the batch was taken.
        let deadline = Date().addingTimeInterval(5)
        var available: Int32 = 0
        repeat {
            // FIONREAD is a function-like macro, which Swift does not import.
            guard ioctl(peer.fileDescriptor, Self.bytesAvailableRequest, &available) == 0 else {
                XCTFail("Could not inspect the peer socket: \(String(cString: strerror(errno)))")
                return blocker
            }
            if available > 0 { return blocker }
            usleep(5_000)
        } while Date() < deadline
        XCTFail("The writer never started on the blocking input")
        return blocker
    }

    /// Reads frames until `count` input bytes arrived, returning them with the kind of every frame.
    private nonisolated static func readInput(_ peer: FileHandle, count: Int) throws -> (input: [UInt8], kinds: [UInt8]) {
        var input: [UInt8] = []
        var kinds: [UInt8] = []
        while input.count < count {
            let (kind, payload) = try readFrame(peer)
            kinds.append(kind)
            if kind == 3 { input.append(contentsOf: payload) }
        }
        return (input, kinds)
    }

    func testInputQueuedBehindAPeerThatStoppedReadingIsKeptWhole() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        let typed = (0..<1_000).map { UInt8(truncatingIfNeeded: $0 % 251) }
        for byte in typed {
            XCTAssertTrue(connection.sendInput([byte][...]), "a fast typist's keystrokes must not be refused while the peer is slow")
        }
        let received = try Self.readInput(peer, count: blocker.count + typed.count).input
        XCTAssertEqual(received.count, blocker.count + typed.count)
        XCTAssertEqual(received, blocker + typed, "every byte arrives once, in the order it was typed")
    }

    func testInputNeverOvertakesAResizeSentBetweenTwoKeystrokes() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        XCTAssertTrue(connection.sendInput(Array("a".utf8)[...]))
        connection.resize(columns: 100, rows: 30)
        XCTAssertTrue(connection.sendInput(Array("b".utf8)[...]))
        let (input, kinds) = try Self.readInput(peer, count: blocker.count + 2)
        XCTAssertEqual(Array(input.suffix(2)), Array("ab".utf8))
        XCTAssertEqual(Array(kinds.suffix(3)), [3, 4, 3], "the resize sits between the two keystrokes")
    }

    func testEachResizeKeepsItsOwnGeometryAndPlaceBetweenInputs() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        XCTAssertTrue(connection.sendInput(Array("A".utf8)[...]))
        connection.resize(columns: 100, rows: 30)
        XCTAssertTrue(connection.sendInput(Array("B".utf8)[...]))
        connection.resize(columns: 120, rows: 40)
        XCTAssertTrue(connection.sendInput(Array("C".utf8)[...]))

        var frames: [(UInt8, Data)] = []
        var inputCount = 0
        while inputCount < blocker.count + 3 {
            let frame = try Self.readFrame(peer)
            frames.append(frame)
            if frame.0 == 3 { inputCount += frame.1.count }
        }
        let tail = Array(frames.suffix(5))
        XCTAssertEqual(tail.map(\.0), [3, 4, 3, 4, 3])
        XCTAssertEqual(tail.map(\.1), [
            Data("A".utf8), Data([0, 100, 0, 30]), Data("B".utf8), Data([0, 120, 0, 40]), Data("C".utf8),
        ], "each resize carries the geometry it was made with, between the keystrokes around it")
    }

    func testResizesWithNoInputBetweenThemStillCollapseIntoOneWrite() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        connection.resize(columns: 100, rows: 30)
        connection.resize(columns: 110, rows: 35)
        connection.resize(columns: 120, rows: 40)
        XCTAssertTrue(connection.sendInput(Array("X".utf8)[...]))

        var frames: [(UInt8, Data)] = []
        var inputCount = 0
        while inputCount < blocker.count + 1 {
            let frame = try Self.readFrame(peer)
            frames.append(frame)
            if frame.0 == 3 { inputCount += frame.1.count }
        }
        let resizes = frames.filter { $0.0 == 4 }
        XCTAssertEqual(resizes.map(\.1), [Data([0, 120, 0, 40])], "only the latest geometry is sent, once")
    }

    func testAControlFrameBetweenTwoResizesKeepsBothAroundIt() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        connection.resize(columns: 100, rows: 30)
        try connection.acknowledgeWorkspaceCheckpoint(sequence: 7)
        connection.resize(columns: 120, rows: 40)
        XCTAssertTrue(connection.sendInput(Array("X".utf8)[...]))
        var frames: [(UInt8, Data)] = []
        var inputCount = 0
        while inputCount < blocker.count + 1 {
            let frame = try Self.readFrame(peer)
            frames.append(frame)
            if frame.0 == 3 { inputCount += frame.1.count }
        }
        XCTAssertEqual(Array(frames.suffix(4)).map(\.0), [4, 13, 4, 3])
    }

    func testAControlFrameClosesTheInputBatchBeforeIt() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        let blocker = stallWriter(connection, peer: peer)
        XCTAssertTrue(connection.sendInput(Array("a".utf8)[...]))
        try connection.acknowledgeWorkspaceCheckpoint(sequence: 7)
        XCTAssertTrue(connection.sendInput(Array("b".utf8)[...]))
        let (input, kinds) = try Self.readInput(peer, count: blocker.count + 2)
        XCTAssertEqual(Array(input.suffix(2)), Array("ab".utf8))
        XCTAssertEqual(Array(kinds.suffix(3)), [3, 13, 3], "the acknowledgement stays between the two keystrokes")
    }

    func testInputPastTheByteBudgetIsRefusedAndControlFramesStillHitTheRequestCap() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { connection.disconnect() }
        defer { withExtendedLifetime(peer) {} }
        XCTAssertTrue(connection.sendInput([UInt8](repeating: 0x41, count: 4 * 1_024 * 1_024)[...]))
        XCTAssertFalse(connection.sendInput([0x42][...]), "4 MiB of waiting input is the limit")

        let (other, otherPeer) = try makeConnection(sendBuffer: 4_096)
        defer { other.disconnect() }
        defer { withExtendedLifetime(otherPeer) {} }
        _ = stallWriter(other, peer: otherPeer)
        var accepted = 0
        var refusal: Error?
        for sequence in 0..<200 {
            do { try other.acknowledgeWorkspaceCheckpoint(sequence: UInt64(sequence)); accepted += 1 }
            catch { refusal = error; break }
        }
        XCTAssertEqual(accepted, 63, "one request is the stalled input write, 63 control frames fit beside it")
        guard case LocalRustTerminalError.backpressure? = refusal else {
            return XCTFail("Control frames report backpressure, got \(String(describing: refusal))")
        }
    }

    func testDisconnectingWithQueuedInputReportsUncertainInput() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { withExtendedLifetime(peer) {} }
        _ = stallWriter(connection, peer: peer)
        for byte in 0..<10 { XCTAssertTrue(connection.sendInput([UInt8(byte)][...])) }
        XCTAssertTrue(connection.disconnectWithUnacknowledgedInput(), "input still waiting for the socket may never arrive")
    }

    func testHandoffKeepsTheScreenAndCompanionStreamWhileInputIsFenced() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_HANDOFF_REPLAY_CHECKPOINT_FIXTURE"] else {
            throw XCTSkip("Run Services/terminal-state/check.sh to generate the handoff checkpoint")
        }
        let checkpoint = try Data(contentsOf: URL(fileURLWithPath: path))
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (first, firstPeer) = try makeConnection(sendBuffer: 4_096)
        let (replacement, replacementPeer) = try makeConnection()
        let server = ReplayServerFixture(first: first, replacement: replacement)
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: .selected("/fixture.sock")) { route, starting in
            XCTAssertEqual(route, .selected("/fixture.sock"))
            return try await server.connect(starting: starting)
        }
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory, continuityIdentifier: UUID()
        )) as? SwiftTermTerminalSession)
        defer {
            session.detach()
            first.disconnect()
            replacement.disconnect()
        }
        session.setRemoteCaptureEnabled(true)
        var notices: [String] = []
        session.onEvent = { event in
            if case .runtimeNotice(let message) = event { notices.append(message) }
        }

        let original = Task.detached {
            try Self.replyToReplayProbe(firstPeer)
            let (operation, launch) = try Self.readFrame(firstPeer)
            XCTAssertEqual(operation, 17)
            let ids = Data(launch.prefix(32))
            let client = Data(ids.suffix(16))
            try Self.writeAttachment(firstPeer, client: client, checkpoint: checkpoint)
            let (ack, sequence) = try Self.readFrame(firstPeer)
            XCTAssertEqual(ack, 13)
            XCTAssertEqual(sequence, Self.sequenceBytes(0))
            try firstPeer.write(contentsOf: Self.frame(0x8a, payload: Self.sequenceBytes(1) + Data("before".utf8)))
            while true {
                let (kind, bytes) = try Self.readFrame(firstPeer)
                if kind == 3 {
                    // On a busy Mac the paste is queued before this is sent, and then shares its frame.
                    XCTAssertEqual(bytes.prefix(4), Data("once".utf8))
                    XCTAssertTrue(bytes.dropFirst(4).allSatisfy { $0 == 0x78 })
                    shutdown(firstPeer.fileDescriptor, SHUT_RDWR)
                    try firstPeer.close()
                    return ids
                }
                XCTAssertEqual(kind, 4)
            }
        }
        try session.start()
        try await Self.until("the original screen displays the first output") {
            session.remoteSequence == 1 && !session.isStarting
        }
        let generation = session.remoteGeneration
        try session.sendRemoteInput(Data("once".utf8), generation: generation)
        // The old peer reads one frame, then closes. The next paste cannot drain
        // into its socket before cutoff, and must never be replayed to the new peer.
        try session.sendRemoteInput(Data(repeating: 0x78, count: 1_024 * 1_024), generation: generation)
        let ids = try await original.value
        try await Self.until("the terminal is reconnecting") { session.isStarting }
        XCTAssertTrue(session.isRunning)
        XCTAssertTrue(session.survivesApplicationTermination)
        XCTAssertTrue(session.contentSnapshot(maximumCharacters: 100).contains("before"))
        XCTAssertEqual(session.remoteGeneration, generation)
        XCTAssertThrowsError(try session.sendRemoteInput(Data("stale".utf8), generation: generation)) {
            XCTAssertEqual($0 as? TerminalRemoteSessionError, .inputTemporarilyUnavailable)
        }
        XCTAssertThrowsError(try session.resizeRemotely(columns: 90, rows: 36, generation: generation)) {
            XCTAssertEqual($0 as? TerminalRemoteSessionError, .inputTemporarilyUnavailable)
        }

        let image = try RemoteTerminalImagePayload(leaseID: UUID(), generation: generation,
            contentType: .png, bytes: Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))
        XCTAssertThrowsError(try session.pasteRemoteImage(image)) {
            XCTAssertEqual($0 as? TerminalRemoteSessionError, .inputTemporarilyUnavailable)
        }
        try await Task.sleep(for: .seconds(9))
        XCTAssertTrue(session.isStarting)
        XCTAssertTrue(session.isRunning)
        XCTAssertEqual(session.remoteGeneration, generation)

        let next = Task.detached {
            try Self.replyToReplayProbe(replacementPeer)
            let (operation, resume) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(operation, 19)
            XCTAssertEqual(resume, ids + Self.sequenceBytes(1))
            try Self.writeAttachment(replacementPeer, client: Data(ids.suffix(16)), checkpoint: nil)
            try replacementPeer.write(contentsOf: Self.frame(0x8a, payload: Self.sequenceBytes(2) + Data("during".utf8)))
            try replacementPeer.write(contentsOf: Self.frame(0x8c, payload: Self.sequenceBytes(2)))
            let (ack, sequence) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(ack, 13)
            XCTAssertEqual(sequence, Self.sequenceBytes(2))
            try replacementPeer.write(contentsOf: Self.frame(0x8a, payload: Self.sequenceBytes(3) + Data("after".utf8)))
            while true {
                let (kind, bytes) = try Self.readFrame(replacementPeer)
                if kind == 3 {
                    XCTAssertEqual(bytes, Data("new".utf8))
                    return
                }
                XCTAssertEqual(kind, 4)
            }
        }
        await server.allowReplacement()
        try await Self.until("replay and subsequent live output reach the terminal") {
            session.remoteSequence == 3 && !session.isStarting
        }
        XCTAssertEqual(session.remoteGeneration, generation)
        XCTAssertEqual(try session.remoteReplay(after: 0).map(\.bytes), ["before", "during", "after"].map { Data($0.utf8) })
        XCTAssertTrue(session.contentSnapshot(maximumCharacters: 100).contains("beforeduringafter"))
        XCTAssertTrue(notices.contains { $0.contains("Some input may not have reached this terminal") })
        try session.sendRemoteInput(Data("new".utf8), generation: generation)
        try await next.value
    }

    func testAnotherShellAfterAQuickReconnectWarnsThatTypedInputMayBeGone() async throws {
        let notices = try await noticesAfterUnansweredInput(shellComingBack: 35)
        XCTAssertEqual(notices, [UncertainInput.message])
    }

    func testTheSameShellAfterAQuickReconnectIsNotWarnedOf() async throws {
        let notices = try await noticesAfterUnansweredInput(shellComingBack: 34)
        XCTAssertEqual(notices, [])
    }

    /// Types into a pane on shell 34, drops its connection before anything answers, and brings the
    /// pane back at once on `shellComingBack`.
    private func noticesAfterUnansweredInput(shellComingBack: UInt8) async throws -> [String] {
        // The screen below was written after one event.
        let checkpoint = try XCTUnwrap(RemoteTerminalSessionOfflineTests.checkpoint)
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (first, firstPeer) = try makeConnection()
        let (resumed, resumedPeer) = try makeConnection()
        let (fresh, freshPeer) = try makeConnection()
        let server = QueuedServerFixture(first: first, afterwards: [resumed, fresh])
        await server.allowAfterwards()
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: .selected("/fixture.sock")) { _, starting in
            try await server.connect(starting: starting)
        }
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory, continuityIdentifier: UUID()
        )) as? SwiftTermTerminalSession)
        defer {
            session.detach()
            first.disconnect()
            resumed.disconnect()
            fresh.disconnect()
        }
        session.maximumReattachJitter = .zero
        session.setRemoteCaptureEnabled(true)
        var notices: [String] = []
        session.onEvent = { event in
            if case .runtimeNotice(let message) = event { notices.append(message) }
        }

        let serving = Task.detached {
            try Self.replyToReplayProbe(firstPeer)
            let (operation, launch) = try Self.readFrame(firstPeer)
            XCTAssertEqual(operation, 17)
            let ids = Data(launch.prefix(32))
            let client = Data(ids.suffix(16))
            try Self.writeAttachment(firstPeer, client: client, checkpoint: checkpoint, sequence: 1)
            XCTAssertEqual(try Self.readFrame(firstPeer).0, 13)
            while try Self.readFrame(firstPeer).0 != 3 {}
            shutdown(firstPeer.fileDescriptor, SHUT_RDWR)

            try Self.replyToReplayProbe(resumedPeer)
            XCTAssertEqual(try Self.readFrame(resumedPeer).0, 19)
            try Self.writeAttachment(resumedPeer, client: client, checkpoint: nil, shell: shellComingBack)
            guard shellComingBack != 34 else {
                try resumedPeer.write(contentsOf: Self.frame(0x8c, payload: Self.sequenceBytes(1)))
                return
            }
            // A shell that is not the one the screen came from is attached to afresh.
            try Self.replyToReplayProbe(freshPeer)
            XCTAssertEqual(try Self.readFrame(freshPeer).0, 18)
            try Self.writeAttachment(freshPeer, client: client, checkpoint: checkpoint,
                                     shell: shellComingBack, sequence: 1)
        }
        try session.start()
        try await Self.until("the pane attaches") { session.isRunning && !session.isStarting }
        try session.sendRemoteInput(Data("once".utf8), generation: session.remoteGeneration)
        try await serving.value
        try await Self.until("the pane is back") {
            !session.isStarting && session.isTransportAttached
                && session.shellProcessID == pid_t(shellComingBack)
        }
        return notices
    }

    func testAPaneResumesThroughReplayAfterWaitingPastItsWindow() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_HANDOFF_REPLAY_CHECKPOINT_FIXTURE"] else {
            throw XCTSkip("Run Services/terminal-state/check.sh to generate the handoff checkpoint")
        }
        let checkpoint = try Data(contentsOf: URL(fileURLWithPath: path))
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (first, firstPeer) = try makeConnection()
        let (probed, _) = try makeConnection()
        let (replacement, replacementPeer) = try makeConnection()
        let server = QueuedServerFixture(first: first, afterwards: [probed, replacement])
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: .selected("/fixture.sock")) { _, starting in
            try await server.connect(starting: starting)
        }
        backend.initialProbeDelay = .milliseconds(20)
        backend.maximumProbeDelay = .milliseconds(20)
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            workingDirectory: FileManager.default.temporaryDirectory, continuityIdentifier: UUID()
        )) as? SwiftTermTerminalSession)
        defer {
            session.detach()
            first.disconnect()
            replacement.disconnect()
        }
        session.rustAttachmentWindows = (resuming: .milliseconds(300), other: .milliseconds(300))
        session.maximumReattachJitter = .zero
        session.setRemoteCaptureEnabled(true)

        let original = Task.detached {
            try Self.replyToReplayProbe(firstPeer)
            let (operation, launch) = try Self.readFrame(firstPeer)
            XCTAssertEqual(operation, 17)
            let ids = Data(launch.prefix(32))
            try Self.writeAttachment(firstPeer, client: Data(ids.suffix(16)), checkpoint: checkpoint)
            let (ack, _) = try Self.readFrame(firstPeer)
            XCTAssertEqual(ack, 13)
            try firstPeer.write(contentsOf: Self.frame(0x8a, payload: Self.sequenceBytes(1) + Data("before".utf8)))
            // Give the pane time to apply it before the frontend goes away.
            try await Task.sleep(for: .milliseconds(300))
            shutdown(firstPeer.fileDescriptor, SHUT_RDWR)
            return ids
        }
        try session.start()
        try await Self.until("the first output is applied") { session.remoteSequence == 1 && !session.isStarting }
        let ids = try await original.value

        // The frontend stays away past the pane's own window, so the pane falls back to the wait.
        try await Self.until("the pane waits for its server") { session.rustRecovery?.isWaitingForServer == true }

        let next = Task.detached {
            try Self.replyToReplayProbe(replacementPeer)
            let (operation, resume) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(operation, 19)
            XCTAssertEqual(resume, ids + Self.sequenceBytes(1))
            try Self.writeAttachment(replacementPeer, client: Data(ids.suffix(16)), checkpoint: nil)
            try replacementPeer.write(contentsOf: Self.frame(0x8a, payload: Self.sequenceBytes(2) + Data("during".utf8)))
            try replacementPeer.write(contentsOf: Self.frame(0x8c, payload: Self.sequenceBytes(2)))
            let (ack, sequence) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(ack, 13)
            XCTAssertEqual(sequence, Self.sequenceBytes(2))
        }
        // The replay that follows has its own, ordinary window, which a loaded machine may need.
        session.rustAttachmentWindows = (resuming: .seconds(30), other: .seconds(30))
        await server.allowAfterwards()
        try await Self.until("the replay completes through the automatic reattach") {
            session.remoteSequence == 2 && !session.isStarting && session.isTransportAttached
        }
        XCTAssertEqual(session.rustRecovery?.isWaitingForServer, false)
        try await next.value
    }

    private actor QueuedServerFixture {
        let first: LocalRustTerminalConnection
        var afterwards: [LocalRustTerminalConnection]
        var allowed = false

        init(first: LocalRustTerminalConnection, afterwards: [LocalRustTerminalConnection]) {
            self.first = first
            self.afterwards = afterwards
        }

        func connect(starting: Bool) throws -> LocalRustTerminalConnection {
            if starting { return first }
            guard allowed, !afterwards.isEmpty else { throw LocalRustTerminalError.frontendUnavailable }
            return afterwards.removeFirst()
        }

        func allowAfterwards() { allowed = true }
    }

    func testUncertainLaunchAttachesToTheRecordedShellWithoutSendingAnotherLaunch() async throws {
        guard let path = ProcessInfo.processInfo.environment["MYTERM_HANDOFF_REPLAY_CHECKPOINT_FIXTURE"] else {
            throw XCTSkip("Run Services/terminal-state/check.sh to generate the handoff checkpoint")
        }
        let checkpoint = try Data(contentsOf: URL(fileURLWithPath: path))
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (first, firstPeer) = try makeConnection()
        let (replacement, replacementPeer) = try makeConnection()
        let server = ReplayServerFixture(first: first, replacement: replacement)
        let selected = LocalRustWorkspaceBackend.HandoffRoute.selected("/fixture.sock")
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: selected) { route, starting in
            XCTAssertEqual(route, selected)
            return try await server.connect(starting: starting)
        }
        let engine = LocalRustWorkspaceTerminalEngine(backend: backend)
        let paneID = UUID()
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/zsh")
        let session = try XCTUnwrap(try engine.makeSession(configuration: .init(
            shell: URL(fileURLWithPath: "/bin/zsh"), workingDirectory: FileManager.default.temporaryDirectory,
            initialCommand: "printf once", environment: ["ZDOTDIR": resources.path], continuityIdentifier: paneID
        )) as? SwiftTermTerminalSession)
        defer {
            session.detach()
            first.disconnect()
            replacement.disconnect()
        }
        await server.allowReplacement()
        let frontend = Task.detached {
            try Self.replyToReplayProbe(firstPeer)
            let (launch, payload) = try Self.readFrame(firstPeer)
            XCTAssertEqual(launch, 17)
            let ids = Data(payload.prefix(32))
            shutdown(firstPeer.fileDescriptor, SHUT_RDWR)

            try Self.replyToReplayProbe(replacementPeer)
            let (attach, reconnect) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(attach, 18)
            XCTAssertEqual(reconnect, ids)
            try Self.writeAttachment(replacementPeer, client: Data(ids.suffix(16)), checkpoint: checkpoint,
                                     shellReady: true)
            let (ack, sequence) = try Self.readFrame(replacementPeer)
            XCTAssertEqual(ack, 13)
            XCTAssertEqual(sequence, Self.sequenceBytes(0))
            var initialCommands = 0
            for _ in 0..<2 {
                let (kind, bytes) = try Self.readFrame(replacementPeer)
                if kind == 3 {
                    initialCommands += 1
                    XCTAssertEqual(bytes, Data("printf once\n".utf8))
                } else {
                    XCTAssertEqual(kind, 4)
                }
            }
            XCTAssertEqual(initialCommands, 1)
        }

        try session.start()
        try await Self.until("the recorded terminal session attaches") { session.isRunning && !session.isStarting }
        try await frontend.value
        XCTAssertEqual(try backend.selection(paneID: paneID)?.route, selected)
    }

    private actor ReplayServerFixture {
        let first: LocalRustTerminalConnection
        let replacement: LocalRustTerminalConnection
        var replacementAvailable = false

        init(first: LocalRustTerminalConnection, replacement: LocalRustTerminalConnection) {
            self.first = first
            self.replacement = replacement
        }

        func connect(starting: Bool) throws -> LocalRustTerminalConnection {
            if starting { return first }
            if replacementAvailable { return replacement }
            throw LocalRustTerminalError.frontendUnavailable
        }

        func allowReplacement() { replacementAvailable = true }
    }

    private nonisolated static func replyToReplayProbe(_ peer: FileHandle) throws {
        let (kind, capability) = try readFrame(peer)
        XCTAssertEqual(kind, 16)
        XCTAssertEqual(capability, Data("terminal-replay-v1".utf8))
        try peer.write(contentsOf: frame(0x89, payload: capability))
    }

    private nonisolated static func writeAttachment(_ peer: FileHandle, client: Data, checkpoint: Data?,
                                                        shellReady: Bool = false, shell: UInt8 = 34,
                                                        sequence: UInt64 = 0) throws {
        try peer.write(contentsOf: frame(0x81, payload: Data([0, 0, 0, 12, 0, 0, 0, shell, shellReady ? 3 : 1])))
        try peer.write(contentsOf: frame(0x84, payload: client + sequenceBytes(1) + Data([1])))
        guard let checkpoint else { return }
        var length = UInt32(checkpoint.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        try peer.write(contentsOf: frame(0x86, payload: sequenceBytes(sequence) + header))
        for index in stride(from: 0, to: checkpoint.count, by: 65_536) {
            try peer.write(contentsOf: frame(0x87, payload: checkpoint.subdata(in: index..<min(index + 65_536, checkpoint.count))))
        }
    }

    private nonisolated static func sequenceBytes(_ sequence: UInt64) -> Data {
        var value = sequence.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }
}
#endif
