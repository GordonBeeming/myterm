#if DEBUG
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import XCTest
@testable import MyTermPlatform

/// What `LocalRustTerminalConnectionTests` and `LocalRustTerminalConnectionOfflineTests` share.
@MainActor
class LocalRustTerminalConnectionTestCase: XCTestCase {
    nonisolated static func readFrame(_ peer: FileHandle) throws -> (UInt8, Data) {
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

    func makeConnection(sendBuffer: Int32? = nil) throws -> (LocalRustTerminalConnection, FileHandle) {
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

    nonisolated static func frame(_ kind: UInt8, payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var frame = Data([kind])
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(payload)
        return frame
    }
}

@MainActor
final class LocalRustTerminalConnectionTests: LocalRustTerminalConnectionTestCase {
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

    func testARefusedInputHasItsOwnTextAndIsNotARetryableOutage() {
        let error = LocalRustTerminalError.inputQueueFull
        XCTAssertEqual(error.localizedDescription, "The terminal isn't reading input, so this input wasn't sent.")
        XCTAssertNotEqual(error.localizedDescription, LocalRustTerminalError.backpressure.localizedDescription)
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(error, resuming: true))
        XCTAssertFalse(SwiftTermTerminalSession.canRetryRustAttachment(error, resuming: false))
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
}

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
        let endpoint = LocalRustTerminalEndpoint(namespace: root, bundledExecutable: nil,
                                                 launchctl: { recorder.run($0) }, launchdSleep: { _ in })
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: endpoint.socketDirectory)
        }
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
