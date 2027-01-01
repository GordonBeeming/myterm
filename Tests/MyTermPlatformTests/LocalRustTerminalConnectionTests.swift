#if DEBUG
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import XCTest
@testable import MyTermPlatform

@MainActor
final class LocalRustTerminalConnectionTests: XCTestCase {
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

    func testReadyMustIdentifyTheAuthenticatedServer() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        try peer.write(contentsOf: Self.frame(0x81, payload: Data([0, 0, 0, 99, 0, 0, 0, 34])))
        do {
            _ = try await connection.nextEvent(expectingReady: true)
            XCTFail("The session accepted a server PID that differs from its authenticated peer")
        } catch LocalRustTerminalError.invalidMessage {
            // The claimed ID cannot substitute for the kernel's process identity.
        }
    }

    func testWrittenInputRemainsUncertainWithoutAnOwnerAcknowledgment() throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let input = Data("still unacknowledged".utf8)
        XCTAssertTrue(connection.sendInput(Array(input)[...]))
        connection.resize(columns: 80, rows: 24)
        let (kind, payload) = try Self.readFrame(peer)
        XCTAssertEqual(kind, 3)
        XCTAssertEqual(payload, input)
        // The serial write queue sends the resize only after completing the input write.
        let (operation, _) = try Self.readFrame(peer)
        XCTAssertEqual(operation, 4)
        XCTAssertTrue(connection.disconnectWithUnacknowledgedInput())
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

    func testARefusedInputHasItsOwnTextAndIsNotARetryableOutage() {
        let error = LocalRustTerminalError.inputQueueFull
        XCTAssertEqual(error.localizedDescription, "The terminal isn't reading input, so this input wasn't sent.")
        XCTAssertNotEqual(error.localizedDescription, LocalRustTerminalError.backpressure.localizedDescription)
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(error, resuming: true))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(error, resuming: false))
    }

    func testDisconnectingWithQueuedInputReportsUncertainInput() throws {
        let (connection, peer) = try makeConnection(sendBuffer: 4_096)
        defer { withExtendedLifetime(peer) {} }
        _ = stallWriter(connection, peer: peer)
        for byte in 0..<10 { XCTAssertTrue(connection.sendInput([UInt8(byte)][...])) }
        XCTAssertTrue(connection.disconnectWithUnacknowledgedInput(), "input still waiting for the socket may never arrive")
    }

    func testWorkspaceAttachmentReceivesControllerAndAuthoritativeGeometry() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let client = UUID()

        try connection.beginWorkspace(sessionID: UUID(), clientID: client, launch: nil)
        let request = try XCTUnwrap(peer.read(upToCount: 37))
        XCTAssertEqual(request.prefix(5), Data([6, 0, 0, 0, 32]))

        try peer.write(contentsOf: Self.frame(0x81, payload: Data([0, 0, 0, 12, 0, 0, 0, 34])))
        var rawClient = client.uuid
        var control = withUnsafeBytes(of: &rawClient) { Data($0) }
        control.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 7, 1])
        try peer.write(contentsOf: Self.frame(0x84, payload: control))
        try peer.write(contentsOf: Self.frame(0x88, payload: Data([0, 101, 0, 38])))

        let attachment = try await connection.workspaceAttachment()
        XCTAssertEqual(attachment.shellPID, 34)
        XCTAssertEqual(attachment.control.owner, client)
        XCTAssertEqual(attachment.control.revision, 7)
        guard case .geometry(let columns, let rows, _) = try await connection.nextWorkspaceEvent() else {
            return XCTFail("The client did not receive the size applied by the server")
        }
        XCTAssertEqual(columns, 101)
        XCTAssertEqual(rows, 38)
    }

    func testCheckpointChunksPrecedeAnExplicitAppliedAcknowledgement() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        try connection.beginWorkspace(sessionID: UUID(), clientID: UUID(), launch: nil, checkpoint: true)
        XCTAssertEqual(try peer.read(upToCount: 37)?.prefix(5), Data([12, 0, 0, 0, 32]))

        try peer.write(contentsOf: Self.frame(0x81, payload: Data([0, 0, 0, 12, 0, 0, 0, 34, 1])))
        try peer.write(contentsOf: Self.frame(0x84, payload: Data(count: 25)))
        try peer.write(contentsOf: Self.frame(0x86, payload: Data([0, 0, 0, 0, 0, 0, 0, 42, 0, 0, 0, 5])))
        try peer.write(contentsOf: Self.frame(0x87, payload: Data([1, 2])))
        try peer.write(contentsOf: Self.frame(0x87, payload: Data([3, 4, 5])))
        let checkpoint = try await connection.workspaceAttachment().checkpoint
        XCTAssertEqual(checkpoint?.sequence, 42)
        XCTAssertEqual(checkpoint?.bytes, Data([1, 2, 3, 4, 5]))

        try connection.acknowledgeWorkspaceCheckpoint(sequence: 42)
        XCTAssertEqual(try peer.read(upToCount: 13), Data([13, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 42]))
    }

    func testHandoffConnectionNegotiatesReplayBeforeSendingSessionIdentity() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached {
            let request = try XCTUnwrap(peer.read(upToCount: 23))
            XCTAssertEqual(request, Self.frame(16, payload: Data("terminal-replay-v1".utf8)))
            try peer.write(contentsOf: Self.frame(0x89, payload: Data("terminal-replay-v1".utf8)))
        }
        try await connection.negotiateWorkspaceReplay()
        try await server.value
    }

    func testOlderServerWithoutReplayReportsAnIncompatibleCapability() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached {
            let (kind, _) = try Self.readFrame(peer)
            XCTAssertEqual(kind, 16)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Start or attach to a terminal session first".utf8)))
        }
        do {
            try await connection.negotiateWorkspaceReplay()
            XCTFail("An unnegotiated stream must not be used for terminal replay")
        } catch LocalRustTerminalError.incompatibleReplay {
            XCTAssertTrue(LocalRustTerminalError.incompatibleReplay.localizedDescription.contains("compatible server"))
        }
        try await server.value
    }

    func testRestoreCommandReachesAServerThatSavesPanes() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let session = try XCTUnwrap(UUID(uuidString: "D04FCE90-76FD-4C6B-AEE7-F00000000001"))
        let client = try XCTUnwrap(UUID(uuidString: "D04FCE90-76FD-4C6B-AEE7-F00000000002"))

        let server = Task.detached { () -> (UInt8, Data) in
            let request = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore saved".utf8)))
            return request
        }
        let saved = try await connection.saveWorkspaceRestore(
            sessionID: session, clientID: client, command: "claude --resume 'abc'",
            directory: URL(fileURLWithPath: "/tmp/agent folder", isDirectory: true))

        XCTAssertEqual(saved, .saved)
        let (kind, payload) = try await server.value
        XCTAssertEqual(kind, 21)
        XCTAssertEqual(payload.prefix(32), Data([
            0xD0, 0x4F, 0xCE, 0x90, 0x76, 0xFD, 0x4C, 0x6B, 0xAE, 0xE7, 0xF0, 0, 0, 0, 0, 1,
            0xD0, 0x4F, 0xCE, 0x90, 0x76, 0xFD, 0x4C, 0x6B, 0xAE, 0xE7, 0xF0, 0, 0, 0, 0, 2,
        ]))
        let settings = try JSONSerialization.jsonObject(with: payload.dropFirst(32)) as? [String: Any]
        XCTAssertEqual(settings?["command"] as? String, "claude --resume 'abc'")
        XCTAssertEqual(settings?["directory"] as? String, "/tmp/agent folder")
    }

    func testRestartRequestCarriesAZeroClientIDAndTheActionAndDecodesTheStatus() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached { () -> (UInt8, Data) in
            let request = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x8d, payload: Data(#"{"state":"waiting","busy":2}"#.utf8)))
            return request
        }

        let answer = try await connection.restartServer(action: .whenIdle)

        XCTAssertEqual(answer, .status(ServerRestartStatus(state: .waiting, busy: 2)))
        let (kind, payload) = try await server.value
        XCTAssertEqual(kind, 23)
        XCTAssertEqual(payload.prefix(16), Data(count: 16))
        let body = try JSONSerialization.jsonObject(with: payload.dropFirst(16)) as? [String: String]
        XCTAssertEqual(body, ["action": "whenIdle"])
    }

    func testRestartRequestNamesTheOwnerItIsFor() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached { () -> Data in
            let (_, payload) = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x8d, payload: Data(#"{"state":"none","busy":0,"ownerPid":9}"#.utf8)))
            return payload
        }
        _ = try await connection.restartServer(action: .now, ownerPid: 4242)
        let body = try JSONSerialization.jsonObject(with: try await server.value.dropFirst(16)) as? [String: Any]
        XCTAssertEqual(body?["action"] as? String, "now")
        XCTAssertEqual(body?["ownerPid"] as? Int, 4242)
    }

    func testEveryRestartActionAndStateRoundTripsThroughTheWireNames() async throws {
        for (action, name) in [(ServerRestartAction.whenIdle, "whenIdle"), (.now, "now"), (.cancel, "cancel"), (.status, "status")] {
            let (connection, peer) = try makeConnection()
            defer { connection.disconnect() }
            let server = Task.detached { () -> Data in
                let (_, payload) = try Self.readFrame(peer)
                try peer.write(contentsOf: Self.frame(0x8d, payload: Data(#"{"state":"restarting","busy":0}"#.utf8)))
                return payload
            }
            let answer = try await connection.restartServer(action: action)
            XCTAssertEqual(answer, .status(ServerRestartStatus(state: .restarting, busy: 0)))
            let payload = try await server.value
            XCTAssertEqual(try JSONSerialization.jsonObject(with: payload.dropFirst(16)) as? [String: String], ["action": name])
        }
    }

    func testAnOlderServerMakesTheRestartRequestUnsupportedRatherThanAFailure() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            let (kind, _) = try Self.readFrame(peer)
            XCTAssertEqual(kind, 23)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Start or attach to a terminal session first".utf8)))
        }
        let answer = try await connection.restartServer(action: .whenIdle)
        XCTAssertEqual(answer, .unsupported)
        try await server.value
    }

    func testAnyOtherEndOfTheRestartRequestIsReportedWithTheServersText() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Restart request refused".utf8)))
        }
        do {
            _ = try await connection.restartServer(action: .now)
            XCTFail("A refused restart must not look like an older server")
        } catch LocalRustTerminalError.server(let message) {
            XCTAssertEqual(message, "Restart request refused")
        }
        try await server.value
    }

    func testRestartStatusCarriesTheOwnerAndAnyWithdrawalErrorAndStillParsesWithoutThem() async throws {
        let full = try ServerRestartAnswer.decode(replyPayload:
            Data(#"{"state":"none","busy":0,"ownerPid":4242,"error":"Could not save panes"}"#.utf8))
        XCTAssertEqual(full, .status(ServerRestartStatus(state: .none, busy: 0, ownerPid: 4242, error: "Could not save panes")))
        let older = try ServerRestartAnswer.decode(replyPayload: Data(#"{"state":"waiting","busy":1}"#.utf8))
        XCTAssertEqual(older, .status(ServerRestartStatus(state: .waiting, busy: 1)))
        guard case .status(let zero) = try ServerRestartAnswer.decode(replyPayload:
            Data(#"{"state":"none","busy":0,"ownerPid":0}"#.utf8)) else { return XCTFail("expected a status") }
        XCTAssertNil(zero.ownerIdentity, "zero is not a process")
    }

    func testAMalformedRestartStatusIsAnInvalidMessage() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x8d, payload: Data(#"{"state":"sideways","busy":1}"#.utf8)))
        }
        do {
            _ = try await connection.restartServer(action: .status)
            XCTFail("An unknown state must not be guessed at")
        } catch LocalRustTerminalError.invalidMessage {
        }
        try await server.value
    }

    func testClearingTheRestoreCommandSendsNoCommand() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached { () -> Data in
            let (_, payload) = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore saved".utf8)))
            return payload
        }
        _ = try await connection.saveWorkspaceRestore(sessionID: UUID(), clientID: UUID(), command: nil, directory: nil)

        let payload = try await server.value
        let settings = try JSONSerialization.jsonObject(with: payload.dropFirst(32)) as? [String: Any]
        XCTAssertNil(settings?["command"])
        XCTAssertNil(settings?["directory"])
        XCTAssertNil(settings?["run"])
    }

    func testAReplacementShellAsksTheServerToRunTheResumeNow() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached { () -> Data in
            let (_, payload) = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore saved".utf8)))
            return payload
        }
        _ = try await connection.saveWorkspaceRestore(
            sessionID: UUID(), clientID: UUID(), command: "codex resume 'abc'", directory: nil, runNow: true)

        let payload = try await server.value
        let settings = try JSONSerialization.jsonObject(with: payload.dropFirst(32)) as? [String: Any]
        XCTAssertEqual(settings?["run"] as? Bool, true)
        XCTAssertNil(settings?["retry"], "a server that predates retries refuses the field")
        XCTAssertNotNil(settings?["revision"] as? UInt64, "every request is ordered, so a late one cannot win")
        XCTAssertEqual(settings?["command"] as? String, "codex resume 'abc'")
    }

    func testAnOlderServerLeavesRestoringTheShellToTheApp() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached {
            let (kind, _) = try Self.readFrame(peer)
            XCTAssertEqual(kind, 21)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Start or attach to a terminal session first".utf8)))
        }
        let saved = try await connection.saveWorkspaceRestore(
            sessionID: UUID(), clientID: UUID(), command: "claude --resume 'abc'", directory: nil)

        XCTAssertEqual(saved, .unsupported, "an older pairing must not be reported as a failure")
        try await server.value
    }

    func testAServerThatAlreadyFinishedTheCommandSaysSo() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore completed".utf8)))
        }
        let outcome = try await connection.saveWorkspaceRestore(
            sessionID: UUID(), clientID: UUID(), command: "claude --resume 'abc'", directory: nil)
        XCTAssertEqual(outcome, .completed)
        try await server.value
    }

    func testARefusedRestoreRequestIsAnErrorNotAnOlderServerOrASuccess() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Invalid terminal restore settings".utf8)))
        }
        do {
            _ = try await connection.saveWorkspaceRestore(
                sessionID: UUID(), clientID: UUID(), command: "x", directory: nil)
            XCTFail("A refused request must not look like it worked, or like an older server")
        } catch LocalRustTerminalError.server(let message) {
            XCTAssertEqual(message, "Invalid terminal restore settings")
        }
        try await server.value
    }

    func testARearmingRequestSaysSo() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached { () -> Data in
            let (_, payload) = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore saved".utf8)))
            return payload
        }
        _ = try await connection.saveWorkspaceRestore(
            sessionID: UUID(), clientID: UUID(), command: "x", directory: nil, revision: 9, rearm: "run-1")
        let settings = try JSONSerialization.jsonObject(with: try await server.value.dropFirst(32)) as? [String: Any]
        XCTAssertEqual(settings?["rearm"] as? String, "run-1")
        XCTAssertEqual(settings?["revision"] as? Int, 9)
    }

    private final class ConnectionQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var connections: [LocalRustTerminalConnection]
        init(_ connections: [LocalRustTerminalConnection]) { self.connections = connections }
        func next() throws -> LocalRustTerminalConnection {
            try lock.withLock {
                guard !connections.isEmpty else { throw LocalRustTerminalError.missingServer }
                return connections.removeFirst()
            }
        }
    }

    func testClosingAPaneWhileItsServerIsRestoringRecordsTheCloseBeforeForgettingIt() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (connection, peer) = try makeConnection()
        let queue = ConnectionQueue([connection])
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in try queue.next() }
        let pane = UUID()
        let selection = try backend.recordLaunch(paneID: pane, replacing: nil)
        // The control query that precedes a stop is answered like every other request: the pane is
        // coming back.
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore is unavailable. Try again shortly.".utf8)))
        }

        try await backend.stopExisting(paneID: pane)
        try await server.value

        XCTAssertNil(try backend.selection(paneID: pane))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: namespace.appendingPathComponent("pending-stops/\(pane.uuidString).json").path),
            "the stop is kept until the owner confirms it")
        let marker = namespace.resolvingSymlinksInPath().appendingPathComponent(
            "restore-state/closed/" + withUnsafeBytes(of: selection.sessionID.uuid) {
                $0.map { String(format: "%02x", $0) }.joined()
            })
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "the owner reads this before it restores anything")
    }

    func testAServerThatStartedButCannotBeSpokenToYetLeavesTheShellAlone() async throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: namespace) }
        let (connection, peer) = try makeConnection()
        let queue = ConnectionQueue([connection])
        let backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: .bundled) { _, _ in try queue.next() }
        // The connection opens, then the server goes away before it answers the replay request.
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            shutdown(peer.fileDescriptor, SHUT_RDWR)
        }
        do {
            try await backend.checkServerForNewSessions()
            XCTFail("An unreachable server cannot confirm anything")
        } catch LocalRustTerminalError.restorePending {
            // Retryable, and not the original "no server", which would replace the shell.
        }
        try await server.value
    }

    func testAServerWaitingToRestoreItsPanesIsNotReportedAsHavingLostThem() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }
        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("Terminal restore is unavailable. Try again shortly.".utf8)))
        }
        do {
            _ = try await connection.saveWorkspaceRestore(sessionID: UUID(), clientID: UUID(), command: "x", directory: nil)
            XCTFail("A server that has not restored the pane cannot take its settings")
        } catch LocalRustTerminalError.restorePending {
            // Retryable, so no replacement shell is started for a pane that is coming back.
        }
        try await server.value
    }

    func testARealRestoreFailureIsNotMistakenForAnOlderServer() async throws {
        let (connection, peer) = try makeConnection()
        defer { connection.disconnect() }

        let server = Task.detached {
            _ = try Self.readFrame(peer)
            try peer.write(contentsOf: Self.frame(0x83, payload: Data("No live terminal session matches this identifier".utf8)))
        }
        do {
            _ = try await connection.saveWorkspaceRestore(sessionID: UUID(), clientID: UUID(), command: "x", directory: nil)
            XCTFail("A missing session cannot save a restore command")
        } catch LocalRustTerminalError.missingSession {
            // The pane is not on this server.
        }
        try await server.value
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
                    XCTAssertEqual(bytes, Data("once".utf8))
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
        let checkpoint = try XCTUnwrap(RemoteTerminalSessionTests.checkpoint)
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
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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

    private nonisolated static func readFrame(_ peer: FileHandle) throws -> (UInt8, Data) {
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
        guard let kind = header.first, count <= 65_536 else { throw LocalRustTerminalError.invalidMessage }
        return (kind, try readExactly(count))
    }

    private nonisolated static func sequenceBytes(_ sequence: UInt64) -> Data {
        var value = sequence.bigEndian
        return withUnsafeBytes(of: &value) { Data($0) }
    }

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

    private func makeConnection(sendBuffer: Int32? = nil) throws -> (LocalRustTerminalConnection, FileHandle) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw SessionHostError.system("create terminal test socket", errno)
        }
        let peer = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        let connection = LocalRustTerminalConnection(descriptor: descriptors[0], peerPID: 12)
        try SessionHostSocket.configure(descriptors[0])
        try SessionHostSocket.configure(descriptors[1])
        if var sendBuffer {
            XCTAssertEqual(setsockopt(descriptors[0], SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size)), 0)
        }
        return (connection, peer)
    }

    private nonisolated static func frame(_ kind: UInt8, payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var frame = Data([kind])
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }
}
#endif

#if DEBUG
/// launchd keeps the definition it loaded, so a restart only picks up new job settings when the job
/// is reloaded. These tests record what the endpoint asks launchd to do.
final class LocalRustServiceReloadTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        var running: Bool
        var registered: Bool
        /// The line launchd prints for the loaded job, or nil when it prints none.
        var spawnType: String?
        var definitionPath: String?
        /// Answers for the next bootstraps, in order; once empty they succeed.
        var bootstrapResults: [LocalRustTerminalEndpoint.LaunchResult] = []

        init(registered: Bool, running: Bool, spawnType: String? = nil) {
            self.registered = registered
            self.running = running
            self.spawnType = spawnType
        }

        var commands: [String] { lock.withLock { recorded.map { $0[0] } } }

        func run(_ arguments: [String]) -> LocalRustTerminalEndpoint.LaunchResult {
            lock.withLock { recorded.append(arguments) }
            if arguments[0] == "bootout" { registered = false }
            if arguments[0] == "bootstrap" {
                let failure = lock.withLock { bootstrapResults.isEmpty ? nil : bootstrapResults.removeFirst() }
                if let failure { return failure }
                registered = true
            }
            if arguments[0] == "print" {
                guard registered else {
                    return .init(status: 113, output: "Could not find service")
                }
                var lines = ["service = {"]
                if running { lines.append("\tpid = 4242") }
                if let spawnType { lines.append("\tspawn type = \(spawnType)") }
                if let definitionPath { lines.append("\tpath = \(definitionPath)") }
                lines.append("}")
                return .init(status: 0, output: lines.joined(separator: "\n"))
            }
            return .init(status: 0, output: "")
        }
    }

    private func makeEndpoint(_ recorder: Recorder) throws -> (LocalRustTerminalEndpoint, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("myterm-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let endpoint = LocalRustTerminalEndpoint(namespace: root, bundledExecutable: nil,
                                                 launchctl: { recorder.run($0) }, launchdSleep: { _ in })
        try FileManager.default.createDirectory(at: endpoint.socketDirectory, withIntermediateDirectories: true)
        return (endpoint, endpoint.socketDirectory.appendingPathComponent("service.plist"))
    }

    private let executable = URL(fileURLWithPath: "/Applications/MyTerm.app/Contents/MacOS/myterm-server")

    func testARunningJobWhoseDefinitionChangedIsReloaded() throws {
        let recorder = Recorder(registered: true, running: true)
        let (endpoint, plist) = try makeEndpoint(recorder)
        try Data("stale definition".utf8).write(to: plist)

        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")

        XCTAssertEqual(recorder.commands, ["print", "bootout", "print", "bootstrap"])
        let written = try Data(contentsOf: plist)
        XCTAssertNotEqual(written, Data("stale definition".utf8))
        let definition = try XCTUnwrap(PropertyListSerialization.propertyList(from: written, format: nil) as? [String: Any])
        XCTAssertEqual(definition["ProcessType"] as? String, "Interactive")
    }

    func testARunningJobWithTheSameDefinitionIsOnlyKickstarted() throws {
        let recorder = Recorder(registered: true, running: true)
        let (endpoint, plist) = try makeEndpoint(recorder)
        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")
        // First load against an unregistered job writes the definition; the second sees it unchanged.
        recorder.registered = true
        let before = recorder.commands.count

        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")

        XCTAssertEqual(Array(recorder.commands.dropFirst(before)), ["print", "kickstart"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path))
    }

    /// Loads the job once so the file on disk matches, then asks again against a loaded job that
    /// reports `spawnType`.
    private func commandsForMatchingFile(spawnType: String?) throws -> [String] {
        let recorder = Recorder(registered: false, running: true)
        let (endpoint, _) = try makeEndpoint(recorder)
        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")
        recorder.registered = true
        recorder.spawnType = spawnType
        let before = recorder.commands.count
        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")
        return Array(recorder.commands.dropFirst(before))
    }

    func testAJobLoadedAsADaemonIsReloadedEvenWhenTheFileMatches() throws {
        XCTAssertEqual(try commandsForMatchingFile(spawnType: "daemon (3)"), ["print", "bootout", "print", "bootstrap"])
    }

    func testAnInteractiveJobWithAMatchingFileIsOnlyKickstarted() throws {
        XCTAssertEqual(try commandsForMatchingFile(spawnType: "interactive (4)"), ["print", "kickstart"])
    }

    func testAJobThatPrintsNoSpawnTypeKeepsTheOldBehaviour() throws {
        XCTAssertEqual(try commandsForMatchingFile(spawnType: nil), ["print", "kickstart"])
    }

    /// A server restarts itself from the definition launchd holds, so the restart flow refreshes it
    /// first. A new app build means a new helper path, and the plist has to name it.
    func testRefreshAfterABinaryChangeWritesTheNewPlistAndReloadsTheLoadedJob() throws {
        let recorder = Recorder(registered: true, running: true, spawnType: "interactive (4)")
        let (endpoint, plist) = try makeEndpoint(recorder)
        try Data("old definition".utf8).write(to: plist)
        let newer = URL(fileURLWithPath: "/Applications/MyTerm.app/Contents/MacOS/newer-server")

        let reloaded = try endpoint.loadService(executable: newer, socketPath: "/tmp/myterm-test.sock", refreshOnly: true)

        XCTAssertTrue(reloaded)
        XCTAssertEqual(recorder.commands, ["print", "bootout", "print", "bootstrap"])
        let definition = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: plist), format: nil) as? [String: Any])
        XCTAssertEqual((definition["ProgramArguments"] as? [String])?.first, newer.path)
    }

    func testRefreshLeavesACurrentJobAndAnUnloadedJobAlone() throws {
        let current = Recorder(registered: false, running: false)
        let (endpoint, _) = try makeEndpoint(current)
        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")
        current.registered = true
        current.running = true
        current.spawnType = "interactive (4)"
        let before = current.commands.count
        XCTAssertFalse(try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock", refreshOnly: true))
        XCTAssertEqual(Array(current.commands.dropFirst(before)), ["print"], "a current job is not even kickstarted")

        let absent = Recorder(registered: false, running: false)
        let (other, plist) = try makeEndpoint(absent)
        XCTAssertFalse(try other.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock", refreshOnly: true))
        XCTAssertEqual(absent.commands, ["print"], "a refresh must not start a server nobody started")
        XCTAssertFalse(FileManager.default.fileExists(atPath: plist.path))
    }

    func testAReloadThatHitsLaunchdsTeardownRaceStillLoadsTheJob() throws {
        let recorder = Recorder(registered: true, running: true, spawnType: "daemon (3)")
        let (endpoint, _) = try makeEndpoint(recorder)
        let eio = LocalRustTerminalEndpoint.LaunchResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
        recorder.bootstrapResults = [eio, eio]

        let reloaded = try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")

        XCTAssertTrue(reloaded)
        XCTAssertEqual(recorder.commands, ["print", "bootout", "print", "bootstrap", "bootstrap", "bootstrap"])
        XCTAssertTrue(recorder.registered, "the job must end up loaded")
    }

    func testARunningJobIsLeftUntouchedWhenTheNewDefinitionCannotBeWritten() throws {
        let recorder = Recorder(registered: true, running: true, spawnType: "daemon (3)")
        let (endpoint, plist) = try makeEndpoint(recorder)
        try Data("old definition".utf8).write(to: plist)
        let directory = plist.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }

        XCTAssertThrowsError(try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock"))

        XCTAssertEqual(recorder.commands, ["print"], "the running job must not be booted out before the new definition is saved")
        XCTAssertTrue(recorder.registered)
    }

    func testARestartPreparationLoadsAJobAFailedReloadLeftUnloaded() throws {
        let recorder = Recorder(registered: false, running: false)
        let (endpoint, plist) = try makeEndpoint(recorder)

        let started = try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock",
                                               refreshOnly: true, startingIfAbsent: true)

        XCTAssertTrue(started)
        XCTAssertEqual(recorder.commands, ["print", "bootstrap"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist.path))
        XCTAssertTrue(recorder.registered)
    }

    func testAReloadThatNeverLoadsThrowsInsteadOfLeavingTheJobUnloadedSilently() throws {
        let recorder = Recorder(registered: true, running: true, spawnType: "daemon (3)")
        let (endpoint, _) = try makeEndpoint(recorder)
        let eio = LocalRustTerminalEndpoint.LaunchResult(status: 5, output: "Bootstrap failed: 5: Input/output error")
        recorder.bootstrapResults = Array(repeating: eio, count: 10)

        XCTAssertThrowsError(try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")) {
            XCTAssertTrue($0.localizedDescription.contains("Input/output error"))
        }
        XCTAssertEqual(recorder.commands.filter { $0 == "bootstrap" }.count, 5)
    }

    private func makeHomeEndpoint(_ recorder: Recorder, handoff: Bool = true) throws -> (LocalRustTerminalEndpoint, URL) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("myterm-login-\(UUID().uuidString)", isDirectory: true)
        let namespace = home.appendingPathComponent("Library/Application Support/myterm", isDirectory: true)
        try FileManager.default.createDirectory(at: namespace, withIntermediateDirectories: true)
        let endpoint = LocalRustTerminalEndpoint(namespace: namespace, bundledExecutable: nil, handoff: handoff,
                                                 launchctl: { recorder.run($0) }, launchdSleep: { _ in }, home: home)
        try SessionHostSocket.prepareDirectory(endpoint.socketDirectory)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: endpoint.socketDirectory)
        }
        return (endpoint, home)
    }

    private func definition(at file: URL) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil) as? [String: Any])
    }

    func testALoginStartJobIsSavedInLaunchAgentsWithTheSharedDefinition() throws {
        let (endpoint, home) = try makeHomeEndpoint(Recorder(registered: false, running: false))

        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")

        let job = endpoint.job
        XCTAssertEqual(job.file, job.loginFile)
        XCTAssertTrue(job.loginFile.path.hasPrefix(home.resolvingSymlinksInPath().path + "/Library/LaunchAgents/"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.runtimeFile.path))
        let saved = try definition(at: job.loginFile)
        XCTAssertEqual(saved["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(saved["KeepAlive"] as? [String: Bool], ["SuccessfulExit": false])
        XCTAssertEqual(saved["ThrottleInterval"] as? Int, 10)
        XCTAssertEqual(saved["ProgramArguments"] as? [String], [executable.path, "/tmp/myterm-test.sock"])
        let environment = try XCTUnwrap(saved["EnvironmentVariables"] as? [String: String])
        XCTAssertEqual(environment, ["MYTERM_RESTORE_DIRECTORY": job.location.restoreDirectory.path])
        let log = try XCTUnwrap(saved["StandardErrorPath"] as? String)
        XCTAssertFalse(log.hasPrefix("/private/tmp"), "launchd cannot open a log in a folder a restart removed")
        XCTAssertEqual(try Data(contentsOf: job.loginFile),
                       try job.definition(executable: executable, socketPath: "/tmp/myterm-test.sock",
                                          association: MacServerPermissionIdentity.launchdAssociation(managed: false)))
    }

    func testTurningLoginStartOffMovesTheDefinitionWithoutTouchingLaunchd() throws {
        let recorder = Recorder(registered: false, running: false)
        let (endpoint, _) = try makeHomeEndpoint(recorder)
        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")
        let job = endpoint.job
        let saved = try Data(contentsOf: job.loginFile)
        let commands = recorder.commands

        try job.setStartsAtLogin(false)

        XCTAssertFalse(job.startsAtLogin)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.loginFile.path))
        XCTAssertEqual(try Data(contentsOf: job.runtimeFile), saved)
        try job.setStartsAtLogin(true)
        XCTAssertEqual(try Data(contentsOf: job.loginFile), saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.runtimeFile.path))
        XCTAssertEqual(recorder.commands, commands)
    }

    /// The first launch after updating: the job was loaded from the runtime folder by the older
    /// release and is serving. Connecting must not reload it; the checked move does that.
    func testAHealthyJobFromAnOlderReleaseIsLeftForTheCheckedMove() throws {
        let recorder = Recorder(registered: true, running: true, spawnType: "interactive (4)")
        let (endpoint, _) = try makeHomeEndpoint(recorder)
        let job = endpoint.job
        let older = try PropertyListSerialization.data(fromPropertyList: [
            "Label": job.location.label, "ProgramArguments": ["/old/myterm-server", "/tmp/myterm-test.sock"],
            "RunAtLoad": true,
        ], format: .xml, options: 0)
        try older.write(to: job.runtimeFile)
        recorder.definitionPath = job.runtimeFile.path

        XCTAssertFalse(try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock"))

        XCTAssertEqual(recorder.commands, ["print"])
        XCTAssertEqual(try Data(contentsOf: job.runtimeFile), older)
        XCTAssertFalse(FileManager.default.fileExists(atPath: job.loginFile.path))

        // With nothing running under it there are no clients to drop, so it is reloaded.
        let dead = Recorder(registered: true, running: false, spawnType: "interactive (4)")
        let (other, _) = try makeHomeEndpoint(dead)
        try older.write(to: other.job.runtimeFile)
        dead.definitionPath = other.job.runtimeFile.path
        XCTAssertTrue(try other.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock"))
        XCTAssertEqual(dead.commands, ["print", "bootout", "print", "bootstrap"])
    }

    func testATemporaryOrUnsplitServerNeverGetsALoginItem() throws {
        let (temporary, _) = try makeEndpoint(Recorder(registered: false, running: false))
        XCTAssertFalse(temporary.job.supportsLoginStart)
        let (unsplit, _) = try makeHomeEndpoint(Recorder(registered: false, running: false), handoff: false)
        XCTAssertFalse(unsplit.job.supportsLoginStart)
    }

    func testAJobThatIsNotLoadedIsBootstrapped() throws {
        let recorder = Recorder(registered: false, running: false)
        let (endpoint, _) = try makeEndpoint(recorder)

        try endpoint.loadService(executable: executable, socketPath: "/tmp/myterm-test.sock")

        XCTAssertEqual(recorder.commands, ["print", "bootstrap"])
    }
}
#endif
