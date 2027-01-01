import Foundation
import MyTermCore
import MyTermUI
import XCTest
@testable import MyTerm

@MainActor
final class ConversationNotificationOfflineTests: XCTestCase {
    private var directory: URL!
    private var poster: RecordingNotificationPoster!
    private var activeFlag: ActiveFlag!
    private var transport: ScriptedConversationTransport!
    private var model: AppModel!
    private var makeModel: (() throws -> AppModel)!
    private var defaultsName: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Conversation/basic-events.jsonl")
        transport = try ScriptedConversationTransport(jsonl: try Data(contentsOf: fixture))
        poster = RecordingNotificationPoster()
        activeFlag = ActiveFlag()
        defaultsName = "myterm-conversation-notification-tests-\(UUID().uuidString)"
        let settings = AgentNotificationSettings(
            channel: .development, defaults: try XCTUnwrap(UserDefaults(suiteName: defaultsName)))
        settings.isEnabled = true
        let scripted: ScriptedConversationTransport = transport
        let poster: RecordingNotificationPoster = poster
        let activeFlag: ActiveFlag = activeFlag
        makeModel = { [directory] in
            let directory = directory!
            return try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            conversationServer: FakeHostServer(
                directory: directory.appendingPathComponent("server")) { scripted },
            agentNotifications: settings,
            makeAgentNotificationPoster: { poster },
            isApplicationActive: { activeFlag.isActive }
            )
        }
    }

    private func start() async throws {
        model = try makeModel()
        await model.setUsesConversations(true)
    }

    override func tearDown() async throws {
        model.conversations.stop()
        model = nil
        makeModel = nil
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        UserDefaults.standard.removePersistentDomain(forName: "MyTermTests.\(directory.lastPathComponent)")
        try FileManager.default.removeItem(at: directory)
    }

    private var session: ConversationSession {
        get throws { try XCTUnwrap(model.conversations.session) }
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The conversation in a tab, followed, with another tab in front of it.
    private func openBehindATerminal() async throws -> MyTermCore.Tab {
        let summaries = try await session.list()
        model.openExistingConversation(try XCTUnwrap(summaries.first))
        let tab = try XCTUnwrap(model.store.selectedWorkspace.allTabs.first(where: \.isConversation))
        let viewModel = model.conversationViewModel(
            for: try XCTUnwrap(tab.conversationSession), workspaceID: model.store.selectedWorkspaceID)
        await viewModel.activate()
        try await waitUntil { viewModel.isLive }
        model.createTerminalTab()
        return tab
    }

    private let gaveUp = ConversationState(
        kind: .waiting, waitingFor: .message, headline: ConversationState.couldNotResumeHeadline)

    private func giveUp() async throws {
        try await transport.append(.stateChanged(gaveUp))
    }

    private func waitForState(_ state: ConversationState) async throws {
        try await waitUntil { model.conversations.session?.timelines["conv-1"]?.state == state }
        // The watcher runs on the turn after the change it observed.
        try await Task.sleep(for: .milliseconds(50))
    }

    private func reconnect(changing: () async throws -> Void) async throws {
        await transport.disconnect()
        try await waitUntil { model.conversations.session?.liveConversations.isEmpty == true }
        try await changing()
        await transport.reconnect()
        try await waitUntil { model.conversations.session?.liveConversations.contains("conv-1") == true }
        try await Task.sleep(for: .milliseconds(100))
    }

    func testGivingUpOnAFollowedConversationPostsOnce() async throws {
        try await start()
        _ = try await openBehindATerminal()
        try await transport.append(.failure(.init(message: "Gave up", code: "resumeFailed")))
        try await giveUp()
        try await waitUntil { !poster.conversationPosts.isEmpty }
        try await reconnect {}

        XCTAssertEqual(poster.conversationPosts.map(\.conversationID), ["conv-1"])
        XCTAssertNotNil(poster.conversationPosts.first?.workspaceID)
    }

    func testAChangeMissedWhileDisconnectedPostsOnceOnReconnect() async throws {
        try await start()
        _ = try await openBehindATerminal()
        try await reconnect { try await giveUp() }
        try await waitUntil { !poster.conversationPosts.isEmpty }
        try await reconnect {}
        XCTAssertEqual(poster.conversationPosts.map(\.conversationID), ["conv-1"])
    }

    func testAConversationAlreadyGivenUpWhenFirstListedPostsNothing() async throws {
        try await giveUp()
        try await start()
        _ = try await openBehindATerminal()
        try await waitForState(gaveUp)
        try await reconnect {}
        XCTAssertTrue(poster.conversationPosts.isEmpty)
    }

    func testAClearedFailureThatHappensAgainPostsAgain() async throws {
        try await start()
        _ = try await openBehindATerminal()
        try await giveUp()
        try await waitUntil { poster.conversationPosts.count == 1 }
        let working = ConversationState(kind: .working)
        try await transport.append(.stateChanged(working))
        try await waitForState(working)
        try await giveUp()
        try await waitUntil { poster.conversationPosts.count == 2 }
    }

    func testTheConversationInFrontPostsNothing() async throws {
        try await start()
        let tab = try await openBehindATerminal()
        model.selectTab(tab.id, in: try XCTUnwrap(model.store.selectedWorkspace.focusedTabGroup).id)
        try await giveUp()
        try await waitForState(gaveUp)
        XCTAssertTrue(poster.conversationPosts.isEmpty)

        activeFlag.isActive = false
        let working = ConversationState(kind: .working)
        try await transport.append(.stateChanged(working))
        try await waitForState(working)
        try await giveUp()
        try await waitUntil { !poster.conversationPosts.isEmpty }
    }

    func testGivingUpOnAConversationNoTabShowsPostsFromItsSummary() async throws {
        try await start()
        _ = try await session.list()
        try await waitUntil { model.conversations.summary(for: "conv-1") != nil }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(poster.conversationPosts.isEmpty)

        // The scripted server pushes to subscribers only, so the list is asked for again.
        try await giveUp()
        _ = try await session.list()
        try await waitUntil { !poster.conversationPosts.isEmpty }
        _ = try await session.list()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(poster.conversationPosts.map(\.conversationID), ["conv-1"])
        XCTAssertNil(poster.conversationPosts.first?.workspaceID)
    }

    func testNothingIsPostedWithNotificationsOff() async throws {
        try await start()
        _ = try await openBehindATerminal()
        model.agentNotifications.isEnabled = false
        try await giveUp()
        try await waitForState(gaveUp)
        XCTAssertTrue(poster.conversationPosts.isEmpty)
    }

    func testTheBannerOpensAConversationNoTabShows() async throws {
        try await start()
        _ = try await session.list()
        _ = model.agentNotificationPoster
        poster.openConversation?("conv-1")
        try await waitUntil { model.store.selectedWorkspace.selectedTab?.conversationSession != nil }
        XCTAssertEqual(model.store.selectedWorkspace.selectedTab?.conversationSession?.conversationID, "conv-1")
    }
}
