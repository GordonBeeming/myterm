import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI
import XCTest
import os
@testable import MyTermCompanion

@MainActor
final class ConversationOfflineTests: XCTestCase {
    func testFixtureServerListsAndOpensAConversation() async throws {
        let account = AccountUITestFixture.account()
        let scene = SceneModel(account: account)
        let server = try await ConversationUITestFixture.makeServer()
        account.adopt(server)
        try await eventually { !server.conversations.isEmpty }
        let summary = try XCTUnwrap(server.conversations.first)
        XCTAssertEqual(summary.title, "Fast input drops")
        XCTAssertEqual(server.usedBaseFolders, ["/tmp/projects"])
        var layout = try XCTUnwrap(account.layout)
        layout.workspaces[0].groups[0].tabs.append(AccountLayout.Tab(
            id: UUID().uuidString, title: "Conversation", kind: .conversation, serverID: server.serverID,
            conversation: .init(id: summary.id, agent: summary.agent.value, baseFolder: summary.baseFolder,
                                folder: summary.folder)))
        account.apply(layout: layout)
        try await eventually {
            let tab = account.projection?.workspaces.first?.groups.first?.tabs.last
            return tab?.title == summary.title && tab?.agentActivity == server.conversations.first?.state.agentActivity
        }

        let route = ConversationRoute(serverID: server.serverID, conversationID: summary.id,
                                      baseFolder: summary.baseFolder)
        scene.showConversation(route)
        XCTAssertEqual(scene.path, [.conversation(route)])
        let model = try XCTUnwrap(server.model(for: route))
        await model.activate()
        try await eventually { model.isLive }
        XCTAssertFalse(model.entries.isEmpty)
        XCTAssertTrue(server.model(for: route) === model)
        await server.close()
    }

    func testAnExistingConversationStillSendsWithConversationsTurnedOff() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: CompanionConversationServer.settingKey)
        defaults.set(false, forKey: CompanionConversationServer.settingKey)
        defer { defaults.set(previous, forKey: CompanionConversationServer.settingKey) }
        let server = try await ConversationUITestFixture.makeServer()
        try await eventually { !server.conversations.isEmpty }
        let summary = try XCTUnwrap(server.conversations.first)
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: summary.id, baseFolder: summary.baseFolder)))
        await model.activate()
        try await eventually { model.isLive }
        model.draft = "Still there?"
        await model.send()
        XCTAssertNil(model.actionError)
        XCTAssertTrue(model.entries.contains { entry in
            if case .userMessage(let message) = entry { message.text == "Still there?" } else { false }
        })
        await server.close()
    }

    func testOnlyReachableWebPagesOpenInTheApp() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        server.resolveNames = { _ in [Data([93, 184, 216, 34])] }
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: nil, baseFolder: "/tmp/projects")))
        // Where a link goes is decided after its name is looked up.
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        }

        XCTAssertTrue(model.opensOnServer(try XCTUnwrap(URL(string: "http://localhost:4000/review"))),
                      "the page card offers it, since the server can load it")
        model.open("http://localhost:4000/review", fromAgent: true)
        try await settle { server.serverTarget != nil }
        XCTAssertNil(server.presentedPage)
        XCTAssertEqual(server.serverTarget?.url.absoluteString, "http://localhost:4000/review",
                       "only the server can load it, so the app opens it there")

        model.open("https://example.com/pull/1", fromAgent: false)
        try await settle { server.presentedPage != nil }
        XCTAssertEqual(server.presentedPage?.url.absoluteString, "https://example.com/pull/1")
        await server.close()
    }

    func testEverySpellingOfTheServersOwnAddressStaysOffThisDevice() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: nil, baseFolder: "/tmp/projects")))

        for host in ["localhost.", "0.0.0.0", "[::1]", "127.1.2.3", "x.localhost"] {
            server.openProblem = nil
            model.open("http://\(host):4000/review", fromAgent: false)
            XCTAssertEqual(server.openProblem, CompanionConversationServer.Opening.serverPage.problem, host)
            XCTAssertNil(server.presentedPage, host)
        }
        await server.close()
    }

    func testAFileSaysWhyItCannotBeOpenedHere() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: nil, baseFolder: "/tmp/projects")))

        model.openFile?("/tmp/projects/notes.txt")

        XCTAssertEqual(server.openProblem, CompanionConversationServer.Opening.serverFile.problem)
        XCTAssertNil(server.presentedPage)
        await server.close()
    }

    func testAHeldMessageSurvivesAServerSwitchAsTheDraft() async throws {
        try await assertAHeldMessageIsKept { _ in }
    }

    /// The send has not run again when the server is left, so it finds the session stopped.
    func testAMessageReleasedAsTheServerIsLeftIsKeptAsTheDraft() async throws {
        try await assertAHeldMessageIsKept { $0.sendAsTyped() }
    }

    private func assertAHeldMessageIsKept(
        beforeClosing: (ConversationViewModel) -> Void
    ) async throws {
        let drafts = ConversationDrafts()
        let server = CompanionConversationServer(serverID: "held-server", name: "Server", drafts: drafts)
        let summary = ConversationSummary(
            id: "c1", title: "Held", agent: .codex, permissions: .ask, baseFolder: "/tmp/a",
            folder: "/tmp/a", state: ConversationState(kind: .idle), updatedAt: "2026-12-28T00:00:00Z",
            archived: false)
        let transport = ScriptedConversationTransport(
            events: [ConversationSequencedEvent(seq: 1, event: .created(summary))])
        // A list still loading holds a message that has to be translated for it.
        await transport.setCatalogue(ConversationCatalogue(agent: .codex, state: .loading))
        await server.follow(transport)
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: "held-server", conversationID: "c1", baseFolder: "/tmp/a")))
        await model.activate()
        try await eventually { model.isLive }
        model.unifiedSkillTrigger = true
        model.draft = "/ping"
        let sending = Task { await model.send() }
        try await eventually { model.heldMessage == "/ping" }

        beforeClosing(model)
        await server.close()
        await sending.value

        XCTAssertEqual(drafts.draft(serverID: "held-server", conversationID: "c1")?.text, "/ping")
    }

    func testTheNewConversationFolderIsFoundByBrowsingTheServer() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        try await eventually { !server.conversations.isEmpty }
        let browser = ServerFolderBrowser()
        XCTAssertEqual(browser.path, "/")

        await browser.load(from: server.session)
        XCTAssertNil(browser.problem)
        XCTAssertEqual(browser.names, ["demo", "website"])

        browser.open("demo")
        XCTAssertEqual(browser.path, "/demo")
        browser.goUp()
        XCTAssertEqual(browser.path, "/")
        await server.close()
    }

    func testALostConversationHostIsGreetedAndSubscribedAgain() async throws {
        let stream = HostLosingStream()
        let link = RelayServerLink(open: { use in try await use(stream) })
        let session = ConversationSession(transport: RelayConversationTransport(link: link),
                                          client: CompanionConversationServer.clientInfo)
        session.start()
        await link.startConversations()
        try await eventually { session.connection == .ready(agents: []) }
        try await session.watchList(true)
        let listsBefore = stream.lists
        let asking = Task { try await session.folders(in: "/") }
        try await eventually { stream.unansweredFolders != nil }

        // What the server sends: the waiting request fails, then the unprompted notice.
        stream.loseHost()

        do {
            _ = try await asking.value
            XCTFail("The request the host died on should fail")
        } catch {}
        try await eventually { stream.lists > listsBefore && session.connection == .ready(agents: []) }
        session.stop()
        await link.close()
    }

    func testTheListIsNotCurrentUntilItArrives() async throws {
        let stream = HostLosingStream(listFails: true)
        let link = RelayServerLink(open: { use in try await use(stream) })
        let server = CompanionConversationServer(serverID: "failing-list", name: "Server")
        await server.follow(RelayConversationTransport(link: link))
        await link.startConversations()

        try await eventually { server.listStatus == .failed("No list today.") }

        stream.listFails = false
        await server.retryList()
        XCTAssertEqual(server.listStatus, .live)
        await server.close()
        await link.close()
    }

    func testLeftConversationsAreReleasedUnlessTheyHoldUnsentText() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        func route(_ id: String) -> ConversationRoute {
            ConversationRoute(serverID: server.serverID, conversationID: id, baseFolder: "/demo")
        }
        let visited = try XCTUnwrap(server.model(for: route("a")))
        server.appeared(visited, for: route("a"))
        server.appeared(visited, for: route("a"))
        server.disappeared(visited, for: route("a"))
        XCTAssertEqual(server.retainedModelCount, 1)
        server.disappeared(visited, for: route("a"))
        XCTAssertEqual(server.retainedModelCount, 0)

        let writing = try XCTUnwrap(server.model(for: route("b")))
        server.appeared(writing, for: route("b"))
        writing.draft = "half a thought"
        server.disappeared(writing, for: route("b"))
        XCTAssertTrue(try XCTUnwrap(server.model(for: route("b"))) === writing)

        let new = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let abandoned = try XCTUnwrap(server.model(for: new))
        server.appeared(abandoned, for: new)
        abandoned.draft = "never sent"
        server.disappeared(abandoned, for: new)
        XCTAssertEqual(server.retainedModelCount, 2)
        XCTAssertEqual(server.resumedNewConversation(), new)
        XCTAssertTrue(try XCTUnwrap(server.model(for: new)) === abandoned)

        abandoned.draft = ""
        XCTAssertNil(server.resumedNewConversation())
        XCTAssertEqual(server.retainedModelCount, 1)
        await server.close()
    }

    func testTextRestoredByACreateThatFailsAfterLeavingCanBeReopened() async throws {
        let stream = HostLosingStream()
        let link = RelayServerLink(open: { use in try await use(stream) })
        let server = CompanionConversationServer(serverID: "slow-create", name: "Server")
        await server.follow(RelayConversationTransport(link: link))
        await link.startConversations()
        try await eventually { server.listStatus == .live }
        let route = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let model = try XCTUnwrap(server.model(for: route))
        server.appeared(model, for: route)
        await model.activate()
        model.draft = "please fix the build"
        XCTAssertTrue(model.canSend)
        let sending = Task { await model.send() }
        try await eventually { stream.unansweredCreate != nil }

        server.disappeared(model, for: route)
        XCTAssertEqual(server.resumedNewConversation(), route)
        stream.refuseCreate()
        await sending.value

        XCTAssertEqual(model.draft, "please fix the build")
        XCTAssertEqual(server.resumedNewConversation(), route)
        XCTAssertTrue(try XCTUnwrap(server.model(for: route)) === model)
        await server.close()
        await link.close()
    }

    func testAFollowUpTypedAfterCreatingBelongsToTheCreatedConversation() async throws {
        let drafts = ConversationDrafts()
        let stream = HostLosingStream()
        let link = RelayServerLink(open: { use in try await use(stream) })
        let server = CompanionConversationServer(serverID: "created", name: "Server", drafts: drafts)
        await server.follow(RelayConversationTransport(link: link))
        await link.startConversations()
        try await eventually { server.listStatus == .live }
        let route = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let model = try XCTUnwrap(server.model(for: route))
        server.appeared(model, for: route)
        await model.activate()
        model.draft = "please fix the build"
        let sending = Task { await model.send() }
        try await eventually { stream.unansweredCreate != nil }
        try stream.acceptCreate(waitingSummary(id: "c1", waitingFor: .message))
        await sending.value
        XCTAssertEqual(model.conversationID, "c1")
        XCTAssertEqual(model.draft, "")

        model.draft = "and the tests"
        XCTAssertNil(server.resumedNewConversation())
        await server.close()
        await link.close()

        let again = CompanionConversationServer(serverID: "created", name: "Server", drafts: drafts)
        await again.follow(ControlledTransport())
        XCTAssertNil(again.resumedNewConversation())
        let fresh = ConversationRoute.new(serverID: again.serverID, baseFolder: "/demo")
        XCTAssertEqual(again.model(for: fresh)?.draft, "")
        let created = ConversationRoute(serverID: again.serverID, conversationID: "c1", baseFolder: "/tmp/a")
        XCTAssertEqual(again.model(for: created)?.draft, "and the tests")
        await again.close()
    }

    func testALargeCatalogueCrossesTheRelayInParts() async throws {
        let entries = (0..<600).map {
            ConversationCatalogueEntry(name: "skill-\($0)", trigger: "/", kind: .skill,
                                       description: String(repeating: "d", count: 200), source: .user)
        }
        let stream = HostLosingStream(features: ["catalogue"],
                                      catalogue: ConversationCatalogue(agent: .claude, state: .ready,
                                                                       triggers: ["/": .list], entries: entries))
        let (session, link) = try await relaySession(over: stream)

        let catalogue = try await session.catalogue(agent: .claude, baseFolder: "/demo")

        XCTAssertEqual(catalogue.entries.count, 600)
        XCTAssertGreaterThan(stream.catalogueFrames, 1)
        session.stop()
        await link.close()
    }

    func testAServerWithoutTheCatalogueFeatureIsNeverAsked() async throws {
        let stream = HostLosingStream()
        let (session, link) = try await relaySession(over: stream)

        let catalogue = try await session.catalogue(agent: .claude, baseFolder: "/demo")

        XCTAssertEqual(catalogue.state, .unavailable)
        XCTAssertFalse(stream.kinds.contains(ConversationRequestKind.catalogue.rawValue))
        session.stop()
        await link.close()
    }

    func testARouteThatDoesNotSayItCarriesTheCatalogueIsNeverSentOne() async throws {
        let stream = HostLosingStream(features: ["catalogue"], routeCarriesFeatures: false)
        let (session, link) = try await relaySession(over: stream)

        let catalogue = try await session.catalogue(agent: .claude, baseFolder: "/demo")

        XCTAssertEqual(catalogue.state, .unavailable)
        XCTAssertFalse(stream.kinds.contains(ConversationRequestKind.catalogue.rawValue))
        session.stop()
        await link.close()
    }

    func testAGroupedAnswerWithNotesCrossesTheRelay() async throws {
        let stream = HostLosingStream(features: ["promptGroups"])
        let (session, link) = try await relaySession(over: stream)

        try await session.answer("q-retry", in: "c1", decision: .question(
            choices: ["backoff"], notes: ["backoff": "cap it at 5 tries"]))

        let sent = try XCTUnwrap(stream.answers.first)
        let answer = try JSONDecoder().decode(ConversationRequest.Answer.self, from: sent)
        XCTAssertEqual(answer.prompt, "q-retry")
        XCTAssertEqual(answer.decision, .question(choices: ["backoff"], notes: ["backoff": "cap it at 5 tries"]))
        session.stop()
        await link.close()
    }

    func testAHalfAnsweredGroupedQuestionIsKeptWhenLeft() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        try await eventually { !server.conversations.isEmpty }
        let summary = try XCTUnwrap(server.conversations.first)
        let route = ConversationRoute(serverID: server.serverID, conversationID: summary.id,
                                      baseFolder: summary.baseFolder)
        let model = try XCTUnwrap(server.model(for: route))
        server.appeared(model, for: route)
        await model.activate()
        try await eventually { model.timeline?.promptGroup("g-reconnect")?.prompts.count == 2 }
        let group = try XCTUnwrap(model.timeline?.promptGroup("g-reconnect"))
        model.select("relay", in: group.prompts[0].request)

        server.disappeared(model, for: route)

        XCTAssertTrue(try XCTUnwrap(server.model(for: route)) === model)
        await server.close()
    }

    private func relaySession(over stream: HostLosingStream) async throws
        -> (ConversationSession, RelayServerLink) {
        let link = RelayServerLink(open: { use in try await use(stream) })
        let session = ConversationSession(transport: RelayConversationTransport(link: link),
                                          client: CompanionConversationServer.clientInfo)
        session.start()
        await link.startConversations()
        try await eventually {
            if case .ready = session.connection { true } else { false }
        }
        return (session, link)
    }

    func testTheUnifiedSkillTriggerIsOffByDefaultAndReachesOpenConversations() async throws {
        let defaults = UserDefaults.standard
        let key = CompanionConversationServer.unifiedSkillTriggerKey
        let previous = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        defer { defaults.set(previous, forKey: key) }
        XCTAssertFalse(defaults.bool(forKey: key))

        let server = try await ConversationUITestFixture.makeServer()
        let open = try XCTUnwrap(server.model(for: .new(serverID: server.serverID, baseFolder: "/demo")))
        XCTAssertFalse(open.unifiedSkillTrigger)

        defaults.set(true, forKey: key)

        try await eventually { open.unifiedSkillTrigger }
        // Kept for later: a conversation opened afterwards, or on another server, starts with it.
        let later = ConversationRoute(serverID: server.serverID, conversationID: "later", baseFolder: "/demo")
        XCTAssertTrue(try XCTUnwrap(server.model(for: later)).unifiedSkillTrigger)
        await server.close()
    }

    func testTheReadingWidthSettingReachesOpenConversations() async throws {
        let defaults = UserDefaults.standard
        let key = CompanionConversationServer.readingWidthKey
        let previous = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        defer { defaults.set(previous, forKey: key) }

        let server = try await ConversationUITestFixture.makeServer()
        let open = try XCTUnwrap(server.model(for: .new(serverID: server.serverID, baseFolder: "/demo")))
        XCTAssertFalse(open.usesReadingWidth)

        defaults.set(true, forKey: key)

        try await eventually { open.usesReadingWidth }
        await server.close()
    }

    func testEveryNewConversationHasItsOwnPaneWhichItsCreatedConversationReuses() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        let first = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let second = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let firstModel = try XCTUnwrap(server.model(for: first))
        server.appeared(firstModel, for: first)

        XCTAssertFalse(try XCTUnwrap(server.model(for: second)) === firstModel)
        XCTAssertTrue(try XCTUnwrap(server.model(for: first)) === firstModel)

        firstModel.onConversationCreated?(waitingSummary(id: "created", waitingFor: .message), nil)
        let opened = ConversationRoute(serverID: server.serverID, conversationID: "created",
                                       baseFolder: "/tmp/a")
        XCTAssertTrue(try XCTUnwrap(server.model(for: opened)) === firstModel)
        await server.close()
    }

    func testTheComposerCanPickAFolderElsewhereOnTheServer() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        let model = try XCTUnwrap(server.model(for: .new(serverID: server.serverID, baseFolder: "/demo")))

        let choosing = Task { await model.choose(.elsewhere) }
        try await eventually { server.isPickingFolder }
        server.finishPickingFolder("/website")
        await choosing.value

        XCTAssertEqual(model.picks.project, "/website")
        XCTAssertEqual(model.baseFolder, "/demo")
        XCTAssertFalse(server.isPickingFolder)
        await server.close()
    }

    func testTheListSaysWhetherItIsCurrent() async throws {
        let transport = ControlledTransport()
        let server = CompanionConversationServer(serverID: "status-server", name: "Server")
        await server.follow(transport)
        XCTAssertEqual(server.listStatus, .connecting)

        transport.report(.disconnected)

        try await eventually { server.listStatus == .reconnecting }
        await server.close()
    }

    func testAShortenedListSaysOlderConversationsAreNotShown() async throws {
        for truncated in [true, false] {
            let stream = HostLosingStream(listIsTruncated: truncated)
            let link = RelayServerLink(open: { use in try await use(stream) })
            let server = CompanionConversationServer(serverID: "long-server", name: "Server")
            await server.follow(RelayConversationTransport(link: link))
            await link.startConversations()
            try await eventually { stream.lists >= 1 && server.listStatus == .live }
            try await Task.sleep(for: .milliseconds(100))

            XCTAssertEqual(server.olderConversationsNotice,
                           truncated ? "Older conversations are not shown" : nil)
            await server.close()
            await link.close()
        }
    }

    func testAFinishedTurnIsNotWaitingForThePerson() async throws {
        for (waitingFor, expected) in [(ConversationWaitingFor.message, false), (.question, true)] {
            let server = CompanionConversationServer(serverID: "badge-server", name: "Server")
            await server.follow(ScriptedConversationTransport(events: [ConversationSequencedEvent(
                seq: 1, event: .created(waitingSummary(id: "c1", waitingFor: waitingFor)))]))
            try await eventually { !server.conversations.isEmpty }
            XCTAssertEqual(server.isWaitingForPerson, expected)
            await server.close()
        }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("condition not met in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
