import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTermCompanion

@MainActor
final class ClosingConversationOfflineTests: XCTestCase {
    private let studio = AccountUITestFixture.servers[0].id
    private let conversation = "c1"

    private func makeScene() async throws -> (SceneModel, AccountModel, ScriptedConversationTransport, TabID) {
        let account = AccountUITestFixture.account()
        account.serverOverride = { _ in RecordingServer() }
        let tabID = UUID()
        var layout = try XCTUnwrap(account.layout)
        layout.workspaces[0].groups[0].tabs.append(AccountLayout.Tab(
            id: tabID.uuidString, title: "Fix the build", kind: .conversation, serverID: studio,
            conversation: .init(id: conversation, agent: "claude", baseFolder: "/srv", folder: "/srv")))
        account.apply(layout: layout)
        let transport = ScriptedConversationTransport(events: [
            ConversationSequencedEvent(seq: 1, event: .created(ConversationSummary(
                id: conversation, title: "Fix the build", agent: .claude, baseFolder: "/srv", folder: "/srv",
                updatedAt: "2027-01-01T00:00:00Z"))),
        ])
        return (SceneModel(account: account), account, transport, TabID(rawValue: tabID))
    }

    private func follow(_ transport: ScriptedConversationTransport, in account: AccountModel) async throws {
        let server = try XCTUnwrap(account.conversationServer(studio))
        await server.follow(transport)
        for _ in 0..<250 where server.listStatus != .live { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(server.listStatus, .live)
    }

    private func ended(_ transport: ScriptedConversationTransport) async throws -> [String] {
        try await transport.received.filter { $0.kind == ConversationRequestKind.interrupt.rawValue }
            .map { try JSONDecoder().decode(ConversationRequest.Interrupt.self, from: $0.payload) }
            .filter { $0.end == true }.map(\.conversation)
    }

    func testClosingAWorkingConversationAsksFirstAndThenEndsIt() async throws {
        let (scene, account, transport, tab) = try await makeScene()
        try await transport.append(.stateChanged(ConversationState(kind: .working)))
        try await follow(transport, in: account)

        let asked = try await scene.closeTab(tab, confirmed: false)
        guard case .needsConfirmation(let running) = asked else { return XCTFail("\(asked)") }
        XCTAssertEqual(running.count, 1)
        var stopped = try await ended(transport)
        XCTAssertEqual(stopped, [])

        let closed = try await scene.closeTab(tab, confirmed: true)
        XCTAssertEqual(closed, .closed)
        stopped = try await ended(transport)
        XCTAssertEqual(stopped, [conversation])
    }

    func testClosingAnIdleConversationEndsItWithoutAsking() async throws {
        let (scene, account, transport, tab) = try await makeScene()
        try await transport.append(.stateChanged(.idle))
        try await follow(transport, in: account)

        let closed = try await scene.closeTab(tab, confirmed: false)
        XCTAssertEqual(closed, .closed)
        let stopped = try await ended(transport)
        XCTAssertEqual(stopped, [conversation])
    }

    func testAConversationClosedWhileItsServerIsAwayIsEndedLater() async throws {
        let (scene, account, transport, tab) = try await makeScene()

        let asked = try await scene.closeTab(tab, confirmed: false)
        guard case .needsConfirmation = asked else { return XCTFail("\(asked)") }
        _ = try await scene.closeTab(tab, confirmed: true)
        let waiting = await account.sendUnsentChanges()
        XCTAssertTrue(waiting)

        // Nothing else asks: the server answering is enough.
        try await follow(transport, in: account)
        var stopped = try await ended(transport)
        for _ in 0..<250 where stopped.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
            stopped = try await ended(transport)
        }
        XCTAssertEqual(stopped, [conversation])
        let left = await account.sendUnsentChanges()
        XCTAssertFalse(left)
    }
}
