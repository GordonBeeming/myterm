import Foundation
import MyTermRemote
@testable import MyTermCompanion

func testConnection(serverID: String = UUID().uuidString) -> ServerConnectionID {
    ServerConnectionID(relayOrigin: "https://relay.example.test", accountID: UUID(), serverID: serverID)
}

func testTerminalRoute(connectionID: ServerConnectionID = testConnection()) -> TerminalRoute {
    TerminalRoute(connectionID: connectionID, workspaceID: UUID(), groupID: UUID(),
                  tabID: UUID(), sessionID: UUID(), title: "Shell")
}

/// Records what a scene asks of a terminal.
final class RecordingTerminalChannel: TerminalChannel, @unchecked Sendable {
    let events: AsyncStream<AccountTerminal.Event>
    private let continuation: AsyncStream<AccountTerminal.Event>.Continuation
    private let lock = NSLock()
    private var input: [Data] = []
    private var closed = false

    init() { (events, continuation) = AsyncStream.makeStream() }

    var sentInput: [Data] { lock.withLock { input } }
    var isClosed: Bool { lock.withLock { closed } }

    func acknowledgeCheckpoint(_ sequence: UInt64) async throws {}
    func setControl(_ take: Bool) async throws {}
    func sendInput(_ data: Data) async throws { lock.withLock { input.append(data) } }
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {}
    func close() async {
        lock.withLock { closed = true }
        continuation.finish()
    }
}
