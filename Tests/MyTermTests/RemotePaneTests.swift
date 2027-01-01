import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import XCTest
@testable import MyTerm
@testable import MyTermUI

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

/// What `RemotePaneTests` and `RemotePaneOfflineTests` share.
@MainActor
class RemotePaneTestCase: XCTestCase {
    let mine = UUID()

    func pane() -> RemoteTerminalSession {
        RemoteTerminalSession(serverName: "Linux box", runtimeConfiguration: .init())
    }

    func servers() -> [AccountLayout.Server] {
        [.init(id: "mac", name: "Mac", platform: "macos", signingKey: ""),
         .init(id: "linux", name: "Linux box", platform: "linux", signingKey: "")]
    }

    func window() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 640, height: 400),
                              styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }
}

@MainActor
final class RemotePaneTests: RemotePaneTestCase {
    private func controller(_ owner: UUID?, connected: Bool = true) -> NativeTerminalWire.Controller {
        .init(owner: owner, revision: 1, ownerConnected: connected)
    }

    func testARemovedServerKeepsItsNameAcrossLaunchesAndOnAMacThatNeverSawIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let seen = RemotePanes()
        seen.namesFile = file
        seen.update(servers: [.init(id: "linux", name: "Build box", platform: "linux", signingKey: "key")])
        seen.update(servers: [])
        XCTAssertEqual(seen.name(of: "linux"), "Build box")

        let relaunched = RemotePanes()
        relaunched.namesFile = file
        XCTAssertEqual(relaunched.name(of: "linux"), "Build box")

        var layout = AccountLayout()
        layout.unknownFields.values["removedServers"] = .array([
            .object(["id": .string("old"), "name": .string("Old laptop")])
        ])
        let fresh = RemotePanes()
        fresh.update(servers: layout.servers, removedNames: RemotePanes.removedNames(in: layout))
        XCTAssertEqual(fresh.name(of: "old"), "Old laptop")
    }

    func testABrowserTabThatBeginsAWorkspaceUsesThatWorkspacesProfile() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, isApplicationActive: { false })
        model.updateGlobalSettings { $0.browserDataScope = .workspace }
        model.remotePanes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        model.remotePanes.update(servers: servers())
        let first = model.store.selectedWorkspaceID
        await model.open(.browser, onOtherServer: "linux",
                         at: .tab(first, model.store.selectedWorkspace.focusedTabGroupID)).value
        let firstsProfile = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.browserSession?.profile)

        await model.open(.browser, onOtherServer: "linux", at: .workspace(nil)).value

        XCTAssertNotEqual(model.store.selectedWorkspaceID, first)
        let profile = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.browserSession?.profile)
        XCTAssertNotEqual(profile.persistentStoreID, firstsProfile.persistentStoreID)
    }

    func testPanesOnScreenAreNeverTakenFrom() async throws {
        let panes = RemotePanes()
        panes.connect(localServerID: "mac", makeServer: { [mine] _ in
            .init(channel: { _ in FakeChannel() }, clientID: mine, launch: { _ in UUID() }, stop: { _ in })
        }, closing: {})
        panes.update(servers: servers())
        let window = window()
        let ids = (0..<(RemotePanes.attachedPerServer + 2)).map { _ in TabID() }
        for tabID in ids {
            let pane = pane()
            panes.add(pane, tabID: tabID, serverID: "linux", session: UUID())
            window.contentView?.addSubview(pane.terminalView())
        }
        XCTAssertEqual(panes.panes.values.filter(\.isLinked).count, ids.count)
        for tabID in ids { panes.release(tabID) }
    }
}
