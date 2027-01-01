import MyTermCore
import MyTermPlatform
@testable import MyTermRemote
import XCTest
@testable import MyTerm

final class ServerChoiceTests: XCTestCase {
    private func server(_ id: String, _ name: String) -> AccountLayout.Server {
        AccountLayout.Server(id: id, name: name, platform: "linux", signingKey: "key")
    }

    func testNoChoiceIsOfferedForOneServer() {
        XCTAssertTrue(ServerChoice(servers: [server("a", "Mine")], localServerID: "a").options.isEmpty)
        XCTAssertTrue(ServerChoice(servers: [], localServerID: nil).options.isEmpty)
    }

    func testThisMacIsOfferedFirstAndNamedOnlyByNil() {
        let choice = ServerChoice(servers: [server("b", "Studio"), server("a", "Mine")], localServerID: "a")
        XCTAssertEqual(choice.options.map(\.serverID), [nil, "b"])
        XCTAssertEqual(choice.options.map(\.name), ["This Mac", "Studio"])
    }

    @MainActor
    func testAServerNameFromTheAccountCannotEscapeItsFolder() {
        XCTAssertEqual(RemoteConversations.folderName("../../etc"), "______etc")
    }

    func testAFileIsPutBackTogetherFromItsPieces() async throws {
        let whole = Data((0..<10).map { UInt8($0) })
        let data = try await AccountFileContents.read(limit: 100, parts: parts([
            (10, 0, whole.prefix(4)), (10, 4, Data(whole.dropFirst(4).prefix(4))), (10, 8, Data(whole.dropFirst(8))),
        ]))
        XCTAssertEqual(data, whole)
    }

    func testAFileThatChangesOrIsTooLargeIsRefused() async {
        // Nothing more comes, though the size says there is more; and a size past the limit.
        for limit in [5, 100] {
            do {
                _ = try await AccountFileContents.read(limit: limit, parts: parts([(10, 0, Data([1]))]))
                XCTFail("read should have failed")
            } catch {
                XCTAssertTrue(error is AccountFileContents.Problem)
            }
        }
    }

    private func parts(_ chunks: [(Int64, Int64, Data)]) -> AsyncThrowingStream<AccountFileChunk, Error> {
        AsyncThrowingStream { continuation in
            for (size, offset, data) in chunks {
                continuation.yield(AccountFileChunk(size: size, offset: offset, data: Data(data)))
            }
            continuation.finish()
        }
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var calls: [String] { lock.withLock { recorded } }
    func record(_ call: String) { lock.withLock { recorded.append(call) } }
}

private final class SilentChannel: RemoteTerminalChannel, @unchecked Sendable {
    let events = AsyncStream<AccountTerminal.Event> { _ in }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws {}
    func setControl(_ take: Bool) async throws {}
    func sendInput(_ input: Data) async throws {}
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {}
    func close() async {}
}

/// What the app does when the pane in front, or the menu, names another server.
@MainActor
final class OtherServerPaneTests: XCTestCase {
    private var directory: URL!
    private var recorder: Recorder!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        recorder = Recorder()
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: "MyTermTests.\(directory.lastPathComponent)")
        try FileManager.default.removeItem(at: directory)
    }

    private func makeModel() throws -> AppModel {
        let model = try AppModel(
            channel: .development, applicationSupportDirectory: directory, terminalEngine: nil,
            startsTerminalProcesses: false, externalWebOpener: { _, _, _ in true },
            isApplicationActive: { false })
        let recorder = recorder!
        model.remotePanes.connect(localServerID: "mac", makeServer: { _ in
            .init(channel: { _ in SilentChannel() }, clientID: UUID(),
                  launch: { request in
                      recorder.record("launch \(request.directory ?? "default")")
                      return UUID()
                  },
                  stop: { _ in recorder.record("stop") },
                  conversations: {
                      recorder.record("conversations")
                      return RemoteConversationLink(
                          transport: ScriptedConversationTransport(events: []), close: {})
                  })
        }, closing: {})
        model.remotePanes.update(servers: [
            .init(id: "mac", name: "Mac", platform: "macos", signingKey: ""),
            .init(id: "linux", name: "Linux box", platform: "linux", signingKey: ""),
        ])
        return model
    }

    private func wait(for condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    private func selected(_ model: AppModel) -> MyTermCore.Tab? { model.store.selectedWorkspace.selectedTab }

    func testNewTabsAndSplitsFollowTheServerOfThePaneInFront() async throws {
        let model = try makeModel()
        model.createTerminalTab(on: .server("linux"))
        try await wait { selected(model)?.serverID == "linux" }
        XCTAssertNotNil(selected(model)?.serverSessionID)

        let count = model.store.selectedWorkspace.allTabs.count
        model.createTerminalTab()
        try await wait { model.store.selectedWorkspace.allTabs.count == count + 1 }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.splitFocusedTerminal(orientation: .horizontal)
        try await wait { model.store.selectedWorkspace.orderedGroups.count == 2 }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.createBrowserTab()
        try await wait { selected(model)?.browserSession != nil }
        XCTAssertEqual(selected(model)?.serverID, "linux")

        model.createTerminalTab(on: .server(nil))
        XCTAssertNil(selected(model)?.serverID)
        XCTAssertNil(model.errorDescription)
    }

    func testAWorkspaceOnAnotherServerStartsNoShellHere() async throws {
        let model = try makeModel()
        let before = model.store.workspaces.count

        model.createWorkspace(on: .server("linux"))
        try await wait { model.store.workspaces.count == before + 1 }

        XCTAssertEqual(model.store.selectedWorkspace.allTabs.map(\.serverID), ["linux"])
        XCTAssertNil(model.errorDescription)
    }

    func testMovingKeepsTheServerAndClosingStopsItsShell() async throws {
        let model = try makeModel()
        model.createTerminalTab(on: .server("linux"))
        try await wait { selected(model)?.serverID == "linux" }
        let tab = try XCTUnwrap(selected(model))
        let group = model.store.selectedWorkspace.focusedTabGroupID

        let moved = model.moveTabToNewGroup(sourceTabGroupID: group, tabID: tab.id, beside: group, edge: .right)
        guard case .moved(let destination) = moved else { return XCTFail("\(moved)") }
        XCTAssertEqual(selected(model)?.serverSessionID, tab.serverSessionID)

        XCTAssertEqual(model.store.selectedWorkspace.focusedTabGroupID, destination)
        model.closeTab(tab.id)
        try await wait { recorder.calls.contains("stop") }
    }

    func testAConversationOnAnotherServerTalksToThatServer() async throws {
        let model = try makeModel()
        model.updateGlobalSettings { $0.usesConversations = true }
        await model.open(
            .conversation, onOtherServer: "linux",
            at: .tab(model.store.selectedWorkspaceID, model.store.selectedWorkspace.focusedTabGroupID),
            directory: "/srv/app").value
        XCTAssertNil(model.errorDescription)
        let tab = try XCTUnwrap(selected(model))
        let pane = try XCTUnwrap(tab.conversationSession)
        XCTAssertEqual(tab.serverID, "linux")
        XCTAssertEqual(pane.baseFolder, "/srv/app")

        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)

        XCTAssertEqual(viewModel.serverName, "Linux box")
        XCTAssertEqual(recorder.calls, ["conversations"])
        XCTAssertNil(model.conversations.model(for: pane.paneID))
        model.releaseConversationPane(pane.paneID)
        XCTAssertNil(model.existingCoordinator(forServer: "linux")?.model(for: pane.paneID))
    }
}
