import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import MyTermUI
import XCTest
@testable import MyTermCompanion

@MainActor
final class MacConversationTests: XCTestCase {
    private var suiteName = ""
    private var defaults = UserDefaults.standard

    override func setUpWithError() throws {
        suiteName = "MacConversationTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: The New block

    func testTheNewBlockSplitsSeventyThirtyWithConversationOverTerminal() {
        let layout = NewBlockLayout(offersConversation: true, stacked: false)
        let frames = layout.frames(width: 288)

        XCTAssertEqual(layout.kinds, [.conversation, .terminal, .browser])
        XCTAssertEqual(frames[0].width, frames[1].width)
        XCTAssertLessThan(frames[0].maxY, frames[1].minY)
        XCTAssertEqual(frames[2].width / (288 - NewBlockLayout.spacing), 0.3, accuracy: 0.01)
        XCTAssertEqual(frames[2].height, frames[1].maxY)
        XCTAssertGreaterThan(frames[2].width, 80, "A 320 point screen still has a browser slice worth tapping")
        for frame in frames {
            XCTAssertGreaterThanOrEqual(min(frame.width, frame.height), NewBlockLayout.minimumSlice)
        }
    }

    func testWithoutConversationsTheTerminalTakesTheLeftColumn() {
        let layout = NewBlockLayout(offersConversation: false, stacked: false)
        let frames = layout.frames(width: 400)

        XCTAssertEqual(layout.kinds, [.terminal, .browser])
        XCTAssertEqual(frames[0].height, NewBlockLayout.height)
        XCTAssertEqual(frames[1].height, NewBlockLayout.height)
    }

    func testAccessibilitySizesStackTheSlices() {
        let frames = NewBlockLayout(offersConversation: true, stacked: true).frames(width: 300, rowHeight: 80)

        XCTAssertEqual(frames.map(\.width), [300, 300, 300])
        XCTAssertEqual(frames.map(\.minY), [0, 88, 176])
    }

    // MARK: Returning to the last pane

    func testAnInboxStyleOpenAndANotificationBothSaveTheirTab() async throws {
        let mac = Mac(tabsPerPane: [2, 2])
        let scene = makeScene()
        await mac.show(on: scene)
        let group = mac.groups[1]
        let tab = group.tabs[1]

        scene.path = [.terminal(mac.terminalRoute(tab, group))]

        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, tab.id)
        XCTAssertEqual(scene.resolvedPaneSelection(in: mac.workspace)?.1.id, tab.id)

        scene.path = []
        let other = mac.groups[0].tabs[1]
        scene.path = [.browser(BrowserRoute(connectionID: Mac.connectionID, workspaceID: mac.workspaceID.rawValue,
                                            groupID: mac.groups[0].id.rawValue, tabID: other.id.rawValue,
                                            title: other.title, url: nil))]

        XCTAssertEqual(makeScene().resolvedPaneSelection(in: mac.workspace)?.1.id, other.id,
                       "A recreated scene reads the same choice")
    }

    func testAStandInDoesNotReplaceATabStillToArrive() {
        let mac = Mac(tabsPerPane: [2])
        let scene = makeScene()
        let created = TabID()
        scene.tabsAwaitingProjection = [created]
        scene.selectPane(PaneSelection(groupID: mac.groups[0].id, tabID: created), for: mac.workspaceID)

        scene.rememberOnScreen(PaneSelection(groupID: mac.groups[0].id, tabID: mac.groups[0].tabs[0].id),
                               in: mac.workspaceID)

        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, created)
    }

    func testATabOpenedFromTheInboxOutranksOneStillToArrive() async {
        let mac = Mac(tabsPerPane: [2])
        let scene = makeScene()
        await mac.show(on: scene)
        let created = TabID()
        scene.tabsAwaitingProjection = [created]
        scene.selectPane(PaneSelection(groupID: mac.groups[0].id, tabID: created), for: mac.workspaceID)
        let opened = mac.groups[0].tabs[1]

        scene.path = [.terminal(mac.terminalRoute(opened, mac.groups[0]))]

        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, opened.id)
        await scene.closeMacConversations()
    }

    // MARK: Older Macs and Macs with conversations off

    func testAnOlderMacStartsNothingAndSaysWhy() async {
        let mac = Mac(tabsPerPane: [1], offers: nil)
        let scene = makeScene()

        await mac.show(on: scene)

        XCTAssertNil(scene.macConversations)
        XCTAssertEqual(scene.conversationNotice(usesConversations: true),
                       "Update MyTerm on this Mac to see its conversations here.")
        XCTAssertNil(scene.conversationNotice(usesConversations: false))
    }

    func testAMacWithConversationsOffStillListsThem() async {
        let mac = Mac(tabsPerPane: [1], offers: false)
        let scene = makeScene()

        await mac.show(on: scene)

        XCTAssertNotNil(scene.macConversations)
        XCTAssertEqual(scene.conversationNotice(usesConversations: true),
                       "Conversations are turned off on this Mac. Turn them on in its settings to start one.")
        await scene.closeMacConversations()
    }

    func testHiddenConversationsAreExplained() async {
        let mac = Mac(tabsPerPane: [1], omitted: true)
        let scene = makeScene()

        await mac.show(on: scene)

        XCTAssertEqual(scene.conversationNotice(usesConversations: false),
                       "Conversations are hidden because this Mac has too many tabs to describe.")
        await scene.closeMacConversations()
    }

    func testAConversationLeftOutOfABigListStaysOpen() async throws {
        let mac = Mac(tabsPerPane: [1])
        let tab = mac.addConversationTab(conversationID: "conv-1")
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        let route = try XCTUnwrap(mac.route(tab, in: scene))
        scene.path = [.conversation(route)]
        let group = mac.groups[0]
        let filtered = RemoteWorkspaceProjection(folders: [], workspaces: [RemoteWorkspaceItem(
            id: mac.workspaceID, title: "Mac", folderID: nil, isPinned: false, color: nil, emoji: nil,
            focusedGroupID: group.id, groups: [RemoteTabGroupProjection(
                id: group.id, selectedTabID: nil, tabs: group.tabs.filter { !$0.isConversation })])],
            offersConversations: false, conversationsOmitted: true)

        scene.projection = filtered
        await scene.applyConversations(in: filtered)
        await scene.reconcileRoutes(in: filtered)
        scene.rememberOnScreen(PaneSelection(groupID: group.id, tabID: group.tabs[0].id), in: mac.workspaceID)

        XCTAssertEqual(scene.path, [.conversation(route)])
        XCTAssertNil(scene.errorMessage)
        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, tab.id)
        await scene.closeMacConversations()
    }

    func testAnOpenConversationKeepsItsPlaceWhileLeftOutOfTheList() throws {
        let mac = Mac(tabsPerPane: [1, 1])
        let tab = mac.addConversationTab(conversationID: "conv-1")
        let full = mac.workspace
        let group = mac.groups[0]
        let filtered = RemoteWorkspaceItem(
            id: full.id, title: full.title, folderID: nil, isPinned: false, color: nil, emoji: nil,
            focusedGroupID: group.id, groups: full.groups.map {
                RemoteTabGroupProjection(id: $0.id, selectedTabID: $0.selectedTabID,
                                         tabs: $0.tabs.filter { !$0.isConversation })
            })
        let open = OpenConversationTab(groupID: group.id, index: 1, tab: tab)

        XCTAssertEqual(filtered.keeping([open]), full)
        XCTAssertEqual(full.keeping([open]), full, "A listed tab is not shown twice")
        XCTAssertEqual(filtered.keeping([]), filtered)
    }

    // MARK: Binding

    func testMovingIntoATabKeepsWhatWasTypedThere() async throws {
        let mac = Mac(tabsPerPane: [0])
        let blank = mac.addConversationTab(conversationID: nil)
        let bound = mac.addConversationTab(conversationID: "conv-1")
        let scene = makeScene()
        let server = try await adopt(on: scene)
        await mac.show(on: scene)
        let origin = try XCTUnwrap(mac.route(blank, in: scene))
        let destination = try XCTUnwrap(mac.route(bound, in: scene))
        let displaced = try XCTUnwrap(server.model(for: destination))
        displaced.draft = "typed in the other tab"
        // The tab that asked holds the conversation the Mac then names the other tab for.
        let moving = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: "conv-1", baseFolder: "/demo")))
        moving.draft = "typed here"
        server.appeared(moving, for: origin)

        server.move(from: origin, to: destination)

        let shown = try XCTUnwrap(server.model(for: destination))
        XCTAssertTrue(shown === moving)
        XCTAssertEqual(shown.draft, "typed in the other tab\ntyped here")
        XCTAssertEqual(displaced.draft, "")
        await scene.closeMacConversations()
    }

    func testAReconnectBetweenCreationAndAttachBindsTheSameTab() async throws {
        let mac = Mac(tabsPerPane: [0])
        let tab = mac.addConversationTab(conversationID: nil)
        let scene = makeScene()
        let server = try await adopt(on: scene)
        await mac.show(on: scene)
        let route = try XCTUnwrap(mac.route(tab, in: scene))
        let model = try XCTUnwrap(server.model(for: route))
        server.appeared(model, for: route)
        scene.shownWorkspaceTab = tab.id.rawValue
        scene.path = [.conversation(route)]
        var attempts = 0
        scene.commandOverride = { _, metadata, payload in
            attempts += 1
            guard attempts > 1 else { throw RemoteError.disconnected }
            return try mac.attach(metadata, payload, to: scene)
        }

        scene.connectionPhase = .disconnected
        model.onConversationCreated?(Self.summary("conv-new"), nil)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(attempts, 0, "Offline, it waits")
        scene.connectionPhase = .online
        scene.resumePendingBinds()
        try await eventually { attempts >= 1 }
        scene.resumePendingBinds()

        try await eventually { scene.pendingBinds.isEmpty }
        XCTAssertEqual(mac.tab(tab.id)?.conversation?.conversationID, "conv-new")
        guard case .conversation(let shown) = scene.path.last else { return XCTFail("route lost") }
        XCTAssertEqual(shown.tabID, tab.id.rawValue)
        XCTAssertEqual(shown.conversationID, "conv-new")
        XCTAssertTrue(server.model(for: shown) === model)
        await scene.closeMacConversations()
    }

    func testATimedOutAttachIsSentAgain() async throws {
        let mac = Mac(tabsPerPane: [0])
        let tab = mac.addConversationTab(conversationID: nil)
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        var attempts = 0
        scene.commandOverride = { _, metadata, payload in
            attempts += 1
            if attempts == 1 { throw RemoteError.timedOut }
            if attempts == 2 {
                throw RemoteCommandFailure(code: "conversation_unavailable", message: "Busy", result: nil)
            }
            return try mac.attach(metadata, payload, to: scene)
        }

        scene.bind(conversationID: "conv-1", replacing: nil, from: try XCTUnwrap(mac.route(tab, in: scene)))

        try await eventually { scene.pendingBinds.isEmpty && attempts == 3 }
        await scene.closeMacConversations()
    }

    func testAWrongTargetDropsTheBindAndSaysSo() async throws {
        let mac = Mac(tabsPerPane: [0])
        let tab = mac.addConversationTab(conversationID: nil)
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        scene.commandOverride = { _, _, _ in
            throw RemoteCommandFailure(code: "wrong_target", message: "Gone", result: nil)
        }

        scene.bind(conversationID: "conv-1", replacing: nil, from: try XCTUnwrap(mac.route(tab, in: scene)))

        try await eventually { scene.pendingBinds.isEmpty }
        XCTAssertEqual(scene.errorMessage, "Gone")
        await scene.closeMacConversations()
    }

    func testAListShowingThePendingConversationSettlesItWithoutAReply() async throws {
        let mac = Mac(tabsPerPane: [1])
        let tab = mac.addConversationTab(conversationID: nil)
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        scene.connectionPhase = .disconnected
        scene.bind(conversationID: "conv-1", replacing: nil, from: try XCTUnwrap(mac.route(tab, in: scene)))

        mac.bind(tab.id, to: "conv-1")
        await mac.show(on: scene)

        XCTAssertTrue(scene.pendingBinds.isEmpty)
        await scene.closeMacConversations()
    }

    func testAPersonWhoMovedOnIsNotPulledBack() async throws {
        let mac = Mac(tabsPerPane: [1])
        let blank = mac.addConversationTab(conversationID: nil)
        let elsewhere = mac.groups[0].tabs[0]
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        let route = try XCTUnwrap(mac.route(blank, in: scene))
        scene.selectPane(PaneSelection(groupID: mac.groups[0].id, tabID: blank.id), for: mac.workspaceID)
        let destination = TabID()
        scene.commandOverride = { _, _, _ in
            try JSONEncoder().encode(RemoteConversationAttachResult(
                workspaceID: mac.workspaceID, groupID: mac.groups[0].id, tabID: destination))
        }
        scene.shownWorkspaceTab = elsewhere.id.rawValue

        scene.bind(conversationID: "conv-1", replacing: nil, from: route)

        try await eventually { scene.pendingBinds.isEmpty }
        XCTAssertNil(scene.requestedTab, "The screen stays where the person went")
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, destination,
                       "The tab that asked now leads to where the conversation is")
        await scene.closeMacConversations()
    }

    func testPickingFromTheListFollowsTheTabTheMacNames() async throws {
        let mac = Mac(tabsPerPane: [1])
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        var sentTab: UUID? = UUID()
        scene.commandOverride = { _, metadata, payload in
            sentTab = metadata.tabID
            return try mac.attach(metadata, payload, to: scene)
        }

        scene.openConversation("conv-1", in: mac.groups[0].id, of: mac.workspaceID)

        try await eventually { scene.pendingBinds.isEmpty }
        XCTAssertNil(sentTab)
        XCTAssertEqual(scene.requestedTab?.tabID, mac.groups[0].tabs.last?.id)
        XCTAssertEqual(scene.paneSelection(for: mac.workspaceID)?.tabID, mac.groups[0].tabs.last?.id)
        await scene.closeMacConversations()
    }

    func testPickingOneOpenInAnotherWorkspaceGoesThere() async throws {
        let mac = Mac(tabsPerPane: [1])
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        scene.selectedWorkspaceID = mac.workspaceID.rawValue
        let there = RemoteConversationAttachResult(workspaceID: WorkspaceID(), groupID: TabGroupID(), tabID: TabID())
        scene.commandOverride = { _, _, _ in try JSONEncoder().encode(there) }

        scene.openConversation("conv-1", in: mac.groups[0].id, of: mac.workspaceID)

        try await eventually { scene.pendingBinds.isEmpty }
        XCTAssertEqual(scene.selectedWorkspaceID, there.workspaceID.rawValue)
        XCTAssertEqual(scene.requestedTab, PaneSelection(groupID: there.groupID, tabID: there.tabID))
        XCTAssertEqual(scene.paneSelection(for: there.workspaceID)?.tabID, there.tabID)
        await scene.closeMacConversations()
    }

    func testANewConversationDoesNotOpenOverWhatWasOpenedMeanwhile() async throws {
        let mac = Mac(tabsPerPane: [1])
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)
        let created = mac.addConversationTab(conversationID: nil)
        scene.openWhenListed = created.id
        let opened = CompanionRoute.terminal(mac.terminalRoute(mac.groups[0].tabs[0], mac.groups[0]))
        scene.path = [opened]

        await mac.show(on: scene)

        XCTAssertEqual(scene.path, [opened])
        await scene.closeMacConversations()
    }

    func testBlankTabsKeepTheirOwnPanesAndDrafts() async throws {
        let mac = Mac(tabsPerPane: [0])
        let first = mac.addConversationTab(conversationID: nil)
        let second = mac.addConversationTab(conversationID: nil)
        let drafts = ConversationDrafts()
        let scene = makeScene()
        let server = try await adopt(on: scene, drafts: drafts)
        await mac.show(on: scene)
        let one = try XCTUnwrap(server.model(for: try XCTUnwrap(mac.route(first, in: scene))))
        let two = try XCTUnwrap(server.model(for: try XCTUnwrap(mac.route(second, in: scene))))
        XCTAssertFalse(one === two)
        one.draft = "first"
        two.draft = "second"

        await scene.closeMacConversations()

        let serverID = SceneModel.macServerID(Mac.connectionID)
        XCTAssertEqual(drafts.draft(serverID: serverID, conversationID: nil, tabID: first.id.rawValue)?.text, "first")
        XCTAssertEqual(drafts.draft(serverID: serverID, conversationID: nil, tabID: second.id.rawValue)?.text,
                       "second")
    }

    func testATabBoundElsewhereReplacesAnOpenPaneAndKeepsItsDraft() async throws {
        let mac = Mac(tabsPerPane: [0])
        let tab = mac.addConversationTab(conversationID: nil)
        let scene = makeScene()
        let server = try await adopt(on: scene)
        await mac.show(on: scene)
        let blank = try XCTUnwrap(server.model(for: try XCTUnwrap(mac.route(tab, in: scene))))
        server.appeared(blank, for: try XCTUnwrap(mac.route(tab, in: scene)))
        blank.draft = "half written"

        mac.bind(tab.id, to: "conv-1")
        await mac.show(on: scene)

        let bound = try XCTUnwrap(server.model(for: try XCTUnwrap(mac.route(tab, in: scene))))
        XCTAssertFalse(bound === blank)
        XCTAssertEqual(bound.conversationID, "conv-1")
        XCTAssertEqual(bound.draft, "half written")
        await scene.closeMacConversations()
    }

    func testChoosingAnotherMacClosesTheConversations() async throws {
        let mac = Mac(tabsPerPane: [0])
        let scene = makeScene()
        _ = try await adopt(on: scene)
        await mac.show(on: scene)

        scene.selectedConnectionID = SavedConnectionID(relayOrigin: "https://other.invalid",
                                                       accountID: UUID(), hostID: UUID())

        XCTAssertNil(scene.macConversations)
    }

    // MARK: The transport

    func testTheTransportIgnoresOtherStreamsAndFailsSendsWithoutOne() async throws {
        let sent = SentTunnel()
        let transport = HostConversationTransport()
        var events = transport.events.makeAsyncIterator()
        let frame = ConversationFrame(kind: 1, payload: Data("x".utf8))
        await assertThrows { try await transport.send(frame) }

        await transport.attach { await sent.record($0) }
        let opened = await sent.all
        let stream = try XCTUnwrap(opened.first).streamID
        await transport.receive(ConversationTunnelParameters(streamID: UUID(), action: .connected))
        await transport.receive(ConversationTunnelParameters(streamID: stream, action: .connected))
        await transport.receive(ConversationTunnelParameters(streamID: UUID(), action: .frame, kind: 9))
        await transport.receive(ConversationTunnelParameters(streamID: stream, action: .frame, kind: 2))

        guard case .connected = await events.next(), case .frame(let received) = await events.next() else {
            return XCTFail("expected connected then a frame")
        }
        XCTAssertEqual(received.kind, 2)
        try await transport.send(frame)
        let actions = await sent.all.map(\.action)
        XCTAssertEqual(actions, [.open, .frame])

        await transport.suspend()
        await assertThrows { try await transport.send(frame) }
        await transport.resume()
        let after = await sent.all
        XCTAssertEqual(after.map(\.action), [.open, .frame, .close, .open])
        XCTAssertNotEqual(after.last?.streamID, stream)
        await transport.close()
    }

    func testOnlyOneFrameIsWithTheConnectionAtATime() async throws {
        let sent = SentTunnel()
        let transport = HostConversationTransport()
        await transport.attach { await sent.record($0) }
        let opened = await sent.all
        await transport.receive(ConversationTunnelParameters(streamID: try XCTUnwrap(opened.first).streamID,
                                                             action: .connected))
        await sent.holdFrames()
        let frame = ConversationFrame(kind: 1, payload: Data("x".utf8))
        let first = Task { try await transport.send(frame) }
        let second = Task { try await transport.send(frame) }

        try await Task.sleep(for: .milliseconds(100))
        let during = await sent.all.filter { $0.action == .frame }.count
        XCTAssertEqual(during, 1)

        await sent.release()
        try await first.value
        try await second.value
        await transport.close()
    }

    func testAReaderThatFallsBehindGetsANewStream() async throws {
        let sent = SentTunnel()
        let transport = HostConversationTransport(sleep: { _ in })
        var events = transport.events.makeAsyncIterator()
        await transport.attach { await sent.record($0) }
        let opened = await sent.all
        let stream = try XCTUnwrap(opened.first).streamID
        await transport.receive(ConversationTunnelParameters(streamID: stream, action: .connected))
        for _ in 0...HostConversationTransport.maximumBufferedEvents {
            await transport.receive(ConversationTunnelParameters(streamID: stream, action: .frame, kind: 2))
        }

        guard case .connected = await events.next(), case .disconnected = await events.next() else {
            return XCTFail("the queued frames are dropped and the loss is reported")
        }
        try await Task.sleep(for: .milliseconds(100))
        let actions = await sent.all.map(\.action)
        XCTAssertEqual(actions, [.open, .close, .open])
        await transport.close()
    }

    // MARK: Through the encrypted connection

    func testAConversationTravelsTheEncryptedConnectionWhileTerminalInputGoesOut() async throws {
        let fixture = try TunnelFixture()
        let host = try TunnelHost(fixture: fixture)
        let connection = CompanionHostConnection(host: fixture.host, transport: host, identity: fixture.identity,
                                                 workerSlot: WorkerConnectionSlot())
        let transport = HostConversationTransport()
        await connection.setConversationHandler { await transport.receive($0) }
        let events = try await connection.connect()
        let online = Task {
            for try await event in events {
                if case .phase(.online) = event { return true }
            }
            return false
        }
        let isOnline = try await online.value
        XCTAssertTrue(isOnline)

        let server = CompanionConversationServer(serverID: "mac:test", name: "Mac")
        server.channel = transport
        await server.follow(transport)
        await transport.attach { try await connection.sendConversationTunnel($0) }

        try await eventually { server.listStatus == .live && !server.conversations.isEmpty }
        let summary = try XCTUnwrap(server.conversations.first)
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: summary.id, baseFolder: summary.baseFolder)))
        await model.activate()
        try await eventually { !model.entries.isEmpty }
        let route = TerminalRoute(connectionID: SavedConnectionID(fixture.host), workspaceID: UUID(),
                                  groupID: UUID(), tabID: UUID(), sessionID: UUID(), title: "t")
        try await connection.sendInput(Data("ls".utf8), route: route, leaseID: UUID(), generation: UUID())
        try await eventuallyAsync { await host.inputs == 1 }

        await server.close()
        await connection.disconnect()
    }

    // MARK: Support

    private func makeScene() -> SceneModel {
        let scene = SceneModel(paneSelections: PaneSelectionStore(defaults: defaults))
        scene.selectedConnectionID = Mac.connectionID
        scene.connectionPhase = .online
        scene.bindRetrySleep = { _ in }
        return scene
    }

    private func adopt(on scene: SceneModel,
                       drafts: ConversationDrafts = ConversationDrafts()) async throws -> CompanionConversationServer {
        let server = CompanionConversationServer(serverID: SceneModel.macServerID(Mac.connectionID), name: "Mac",
                                                 drafts: drafts)
        let url = try XCTUnwrap(Bundle.main.url(forResource: "basic-events", withExtension: "jsonl"))
        scene.adopt(server)
        await server.follow(try ScriptedConversationTransport(jsonl: Data(contentsOf: url)))
        return server
    }

    private static func summary(_ id: String) -> ConversationSummary {
        ConversationSummary(id: id, title: "New", agent: .scripted, permissions: .ask, baseFolder: "/demo",
                            folder: "/demo", state: ConversationState(kind: .idle),
                            updatedAt: "2026-12-28T00:00:00Z", archived: false)
    }

    private func assertThrows(_ work: () async throws -> Void) async {
        do {
            try await work()
            XCTFail("expected an error")
        } catch {}
    }

    private func eventually(_ condition: () -> Bool) async throws {
        try await eventuallyAsync { condition() }
    }

    private func eventuallyAsync(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("condition not met in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// One workspace as a paired Mac would describe it.
@MainActor
private final class Mac {
    static let connectionID = SavedConnectionID(relayOrigin: "https://mac.invalid",
                                                accountID: UUID(), hostID: UUID())
    let workspaceID = WorkspaceID()
    private(set) var groups: [RemoteTabGroupProjection]
    private let offers: Bool?
    private let omitted: Bool?

    init(tabsPerPane: [Int], offers: Bool? = true, omitted: Bool? = nil) {
        self.offers = offers
        self.omitted = omitted
        groups = tabsPerPane.map { count in
            let tabs = (0..<count).map { _ in
                RemoteTabProjection(id: TabID(), title: "shell", kind: .terminal,
                                    terminalSessionID: TerminalSessionID())
            }
            return RemoteTabGroupProjection(id: TabGroupID(), selectedTabID: tabs.last?.id, tabs: tabs)
        }
    }

    var workspace: RemoteWorkspaceItem {
        RemoteWorkspaceItem(id: workspaceID, title: "Mac", folderID: nil, isPinned: false, color: nil,
                            emoji: nil, focusedGroupID: groups.first?.id, groups: groups)
    }

    var projection: RemoteWorkspaceProjection {
        RemoteWorkspaceProjection(folders: [], workspaces: [workspace], offersConversations: offers,
                                  conversationsOmitted: omitted)
    }

    func show(on scene: SceneModel) async {
        scene.projection = projection
        await scene.applyConversations(in: projection)
    }

    func tab(_ id: TabID) -> RemoteTabProjection? { groups.flatMap(\.tabs).first { $0.id == id } }

    private func conversationTab(_ id: TabID, _ conversationID: String?) -> RemoteTabProjection {
        RemoteTabProjection(id: id, title: "Conversation", kind: .conversation, terminalSessionID: nil,
                            conversation: RemoteConversationProjection(
                                conversationID: conversationID, agent: .scripted, baseFolder: "/demo",
                                folder: "/demo"))
    }

    func addConversationTab(conversationID: String?) -> RemoteTabProjection {
        let tab = conversationTab(TabID(), conversationID)
        replaceTabs(of: 0) { $0 + [tab] }
        return tab
    }

    func bind(_ id: TabID, to conversationID: String) {
        for index in groups.indices where groups[index].tabs.contains(where: { $0.id == id }) {
            replaceTabs(of: index) { $0.map { $0.id == id ? conversationTab(id, conversationID) : $0 } }
        }
    }

    private func replaceTabs(of index: Int, _ change: ([RemoteTabProjection]) -> [RemoteTabProjection]) {
        let group = groups[index]
        groups[index] = RemoteTabGroupProjection(id: group.id, selectedTabID: group.selectedTabID,
                                                 tabs: change(group.tabs))
    }

    func route(_ tab: RemoteTabProjection, in scene: SceneModel) -> ConversationRoute? {
        scene.conversationRoute(for: tab, groupID: groups[0].id, workspaceID: workspaceID)
    }

    func terminalRoute(_ tab: RemoteTabProjection, _ group: RemoteTabGroupProjection) -> TerminalRoute {
        TerminalRoute(connectionID: Self.connectionID, workspaceID: workspaceID.rawValue,
                      groupID: group.id.rawValue, tabID: tab.id.rawValue, sessionID: UUID(), title: tab.title)
    }

    /// Binds as the Mac does, then sends the list that shows it.
    func attach(_ metadata: MessageMetadata, _ payload: Data, to scene: SceneModel) throws -> Data {
        let request = try JSONDecoder().decode(RemoteConversationAttachPayload.self, from: payload)
        let id: TabID
        if let tabID = metadata.tabID {
            id = TabID(rawValue: tabID)
            bind(id, to: request.conversationID)
        } else {
            id = addConversationTab(conversationID: request.conversationID).id
        }
        scene.projection = projection
        return try JSONEncoder().encode(RemoteConversationAttachResult(
            workspaceID: workspaceID, groupID: groups[0].id, tabID: id))
    }
}

private actor SentTunnel {
    private(set) var all: [ConversationTunnelParameters] = []
    private var holds = false
    private var held: [CheckedContinuation<Void, Never>] = []

    func holdFrames() { holds = true }

    func record(_ parameters: ConversationTunnelParameters) async {
        all.append(parameters)
        if holds, parameters.action == .frame { await withCheckedContinuation { held.append($0) } }
    }

    func release() {
        holds = false
        for waiter in held { waiter.resume() }
        held = []
    }
}

private struct TunnelFixture: Sendable {
    let host: SavedHostDescriptor
    let identity = CompanionIdentity(localDeviceID: UUID(), agreementKey: P256.KeyAgreement.PrivateKey(),
                                     notificationSigningKey: P256.Signing.PrivateKey())
    let hostAgreement = P256.KeyAgreement.PrivateKey()
    let hostSigning = P256.Signing.PrivateKey()

    init() throws {
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        host = try SavedHostDescriptor(
            relay: relay, accountID: UUID(), clientDeviceID: identity.localDeviceID, hostID: UUID(),
            name: "Paired Mac", pinnedPublicKey: hostAgreement.publicKey.x963Representation,
            notificationSigningPublicKey: hostSigning.publicKey.x963Representation)
    }

    func channel(epoch: UUID, runtimeID: UUID?) -> SecureRelayChannel {
        func binding(_ direction: ChannelDirection) -> ChannelBinding {
            let fromHost = direction == .hostToClient
            return ChannelBinding(
                relay: host.relay, accountID: host.accountID, hostID: host.hostID, runtimeID: runtimeID,
                epoch: epoch, senderID: fromHost ? host.hostID : identity.localDeviceID,
                recipientID: fromHost ? identity.localDeviceID : host.hostID,
                purpose: runtimeID == nil ? .hello : .application, direction: direction)
        }
        return SecureRelayChannel(identity: hostAgreement, pinnedPeer: identity.agreementKey.publicKey,
                                  outboundBinding: binding(.hostToClient), inboundBinding: binding(.clientToHost))
    }
}

/// A paired Mac's end of the encrypted link, with a scripted conversation host behind its tunnel.
private actor TunnelHost: CompanionRelayTransport {
    private let fixture: TunnelFixture
    private let conversations: ScriptedConversationTransport
    private let peerID = UUID()
    private let runtimeID = UUID()
    private var continuation: AsyncThrowingStream<RelayTransportEvent, Error>.Continuation?
    private var hello: SecureRelayChannel?
    private var application: SecureRelayChannel?
    private var applicationEpoch: UUID?
    private let inbound: AsyncStream<Data>
    private let inboundContinuation: AsyncStream<Data>.Continuation
    private var reader: Task<Void, Never>?
    private var pump: Task<Void, Never>?
    private var streamID: UUID?
    private(set) var inputs = 0

    init(fixture: TunnelFixture) throws {
        self.fixture = fixture
        let url = try XCTUnwrap(Bundle.main.url(forResource: "basic-events", withExtension: "jsonl"))
        conversations = try ScriptedConversationTransport(jsonl: Data(contentsOf: url))
        (inbound, inboundContinuation) = AsyncStream.makeStream()
    }

    func connect(accessToken: String) throws -> AsyncThrowingStream<RelayTransportEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<RelayTransportEvent, Error>.makeStream()
        self.continuation = continuation
        let peer = try JSONDecoder().decode(RelayPeer.self, from: Data("""
            {"connection_id":"\(peerID)","role":"host","transport_online":true}
            """.utf8))
        continuation.yield(.ready(RelayReady(protocolVersion: 1, connectionID: UUID(), hostID: fixture.host.hostID,
                                             role: .client, maxFrameBytes: 65_536, heartbeatSeconds: 30)))
        continuation.yield(.peer(peer))
        // Opened strictly in the order they arrived, as the channel's sequence numbers require.
        reader = Task {
            for await payload in inbound {
                do { try await handle(payload) } catch { continuation.finish(throwing: error) }
            }
        }
        return stream
    }

    func send(destinationConnectionID: UUID, payload: Data) async throws {
        inboundContinuation.yield(payload)
    }

    private func handle(_ payload: Data) async throws {
        if let application {
            try await handle(try await application.open(payload))
        } else if let hello, let applicationEpoch {
            guard case .hello = try await hello.open(payload) else { throw RemoteError.invalidMessage }
            application = fixture.channel(epoch: applicationEpoch, runtimeID: runtimeID)
        } else {
            guard case .encryptedFrame(let frame) = try RelayApplicationPacket.decode(payload) else {
                throw RemoteError.invalidMessage
            }
            let epoch = try EncryptedEnvelope.decode(frame, relay: fixture.host.relay).binding.epoch
            let channel = fixture.channel(epoch: epoch, runtimeID: nil)
            guard case .hello(_, let challenge) = try await channel.open(payload) else {
                throw RemoteError.invalidMessage
            }
            let response = try HelloHandshake.response(
                to: challenge, hostDeviceID: fixture.host.hostID, agreementKey: fixture.hostAgreement.publicKey,
                notificationSigningKey: fixture.hostSigning.publicKey,
                capabilities: [ConversationTunnelParameters.capability])
            applicationEpoch = response.applicationEpoch
            hello = channel
            try await yield(.hello(MessageMetadata(hostID: fixture.host.hostID, runtimeID: runtimeID), response),
                            over: channel)
        }
    }

    private func handle(_ message: InnerMessage) async throws {
        switch message {
        case .conversationTunnel(_, let parameters):
            switch parameters.action {
            case .open:
                streamID = parameters.streamID
                try await tunnel(.connected)
                pump = Task {
                    for await event in conversations.events {
                        guard case .frame(let frame) = event else { continue }
                        do { try await tunnel(.frame, frame: frame) } catch { return }
                    }
                }
            case .frame:
                guard let kind = parameters.kind else { throw RemoteError.invalidMessage }
                try await conversations.send(ConversationFrame(kind: kind, payload: parameters.payload))
            case .close:
                pump?.cancel()
            case .connected, .disconnected:
                throw RemoteError.invalidMessage
            }
        case .input:
            inputs += 1
        default:
            break
        }
    }

    private func tunnel(_ action: ConversationTunnelAction, frame: ConversationFrame? = nil) async throws {
        guard let application, let streamID else { throw RemoteError.disconnected }
        try await yield(.conversationTunnel(
            MessageMetadata(hostID: fixture.host.hostID, runtimeID: runtimeID),
            ConversationTunnelParameters(streamID: streamID, action: action, kind: frame?.kind,
                                         payload: frame?.payload ?? Data())), over: application)
    }

    private func yield(_ message: InnerMessage, over channel: SecureRelayChannel) async throws {
        let packet = try await channel.seal(message)
        continuation?.yield(.application(sourceConnectionID: peerID, payload: packet))
    }

    func acknowledgeApplication(from connectionID: UUID) {}
    func discardApplication(from connectionID: UUID) {}
    func reauthenticate(accessToken: String) {}
    func ping() {}

    func disconnect() {
        pump?.cancel()
        inboundContinuation.finish()
        continuation?.finish()
    }
}
