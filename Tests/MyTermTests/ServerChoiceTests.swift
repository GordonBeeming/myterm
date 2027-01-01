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

final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var calls: [String] { lock.withLock { recorded } }
    func record(_ call: String) { lock.withLock { recorded.append(call) } }
}

final class SilentChannel: RemoteTerminalChannel, @unchecked Sendable {
    let events = AsyncStream<AccountTerminal.Event> { _ in }
    func acknowledgeCheckpoint(_ sequence: UInt64) async throws {}
    func setControl(_ take: Bool) async throws {}
    func sendInput(_ input: Data) async throws {}
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {}
    func close() async {}
}

/// What `OtherServerPaneTests` and `OtherServerPaneOfflineTests` share.
@MainActor
class OtherServerPaneTestCase: XCTestCase {
    var directory: URL!
    var recorder: Recorder!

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

    func makeModel() throws -> AppModel {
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

    func selected(_ model: AppModel) -> MyTermCore.Tab? { model.store.selectedWorkspace.selectedTab }
}

/// What the app does when the pane in front, or the menu, names another server.
@MainActor
final class OtherServerPaneTests: OtherServerPaneTestCase {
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
