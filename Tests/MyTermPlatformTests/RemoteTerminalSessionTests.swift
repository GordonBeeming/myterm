import AppKit
import Foundation
import MyTermCore
@testable import MyTermRemote
@testable import SwiftTerm
import XCTest
@testable import MyTermPlatform

final class FakeChannel: RemoteTerminalChannel, @unchecked Sendable {
    let events: AsyncStream<AccountTerminal.Event>
    private let continuation: AsyncStream<AccountTerminal.Event>.Continuation
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] { lock.withLock { recorded } }

    init() { (events, continuation) = AsyncStream.makeStream() }

    private func record(_ call: String) { lock.withLock { recorded.append(call) } }
    func send(_ event: AccountTerminal.Event) { continuation.yield(event) }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws { record("ack \(sequence)") }
    func setControl(_ take: Bool) async throws { record("control \(take)") }
    func sendInput(_ input: Data) async throws { record("input \(String(decoding: input, as: UTF8.self))") }
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {
        record("resize \(columns)x\(rows)")
    }
    func close() async { record("close") }
}

final class Uploads: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [Data] = []
    var all: [Data] { lock.withLock { held } }
    func add(_ data: Data) { lock.withLock { held.append(data) } }
}

/// What `RemoteTerminalSessionTests` and `RemoteTerminalSessionOfflineTests` share.
@MainActor
class RemoteTerminalSessionTestCase: XCTestCase {
    let mine = UUID()
    var events: [TerminalSessionEvent] = []
    let uploads = Uploads()

    func controller(_ owner: UUID?, connected: Bool = true) -> NativeTerminalWire.Controller {
        .init(owner: owner, revision: 1, ownerConnected: connected)
    }

    func makeSession(pasteboard: NSPasteboard = .general) -> (RemoteTerminalSession, FakeChannel) {
        let session = RemoteTerminalSession(serverName: "Linux box", runtimeConfiguration: .init(),
                                            pasteboard: pasteboard)
        session.terminal.frame = NSRect(x: 0, y: 0, width: 640, height: 384)
        session.onEvent = { [weak self] in self?.events.append($0) }
        let channel = FakeChannel()
        session.connect(RemoteTerminalLink(channel: channel, clientID: mine) { [uploads] data in
            uploads.add(data)
            return "/srv/server images/shot.png"
        })
        return (session, channel)
    }
}

@MainActor
final class RemoteTerminalSessionTests: RemoteTerminalSessionTestCase {
    func testControlIsNeverTakenFromADeviceThatIsUsingIt() {
        XCTAssertTrue(RemotePaneState.takesControl(from: controller(nil, connected: false), clientID: mine))
        XCTAssertTrue(RemotePaneState.takesControl(from: controller(UUID(), connected: false), clientID: mine))
        XCTAssertFalse(RemotePaneState.takesControl(from: controller(UUID()), clientID: mine))
    }

    func testATurnThatEndedBeforeThePaneOpenedIsNotNews() throws {
        let (session, _) = makeSession()
        events = []
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"agent":"claude","agentState":"finished"}"#.utf8)))
        XCTAssertEqual(events, [.serverAgentStatus(.init(agent: "claude", activity: .ready), isRestoration: true)])
    }

    func testTheServersListSaysWhatClosingWouldInterrupt() throws {
        let (session, _) = makeSession()
        XCTAssertNil(session.activeForegroundProcessName)
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"process":"vim"}"#.utf8)))
        XCTAssertEqual(session.activeForegroundProcessName, "vim")
        session.apply(listing: try JSONDecoder().decode(AccountSession.self, from: Data(
            #"{"id":"a","running":true,"process":null}"#.utf8)))
        XCTAssertNil(session.activeForegroundProcessName)
    }

    func testTheRuleSharedWithThisMacsTerminals() {
        XCTAssertTrue(UncertainInput.isWorthSaying(shellChanged: true, gapWasNoticeable: false))
        XCTAssertTrue(UncertainInput.isWorthSaying(shellChanged: false, gapWasNoticeable: true))
        XCTAssertFalse(UncertainInput.isWorthSaying(shellChanged: false, gapWasNoticeable: false))
    }
}
