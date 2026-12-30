import MyTermCore
import MyTermRemote
import MyTermUI
import XCTest
import os
@testable import MyTermCompanion

@MainActor
final class ConversationTests: XCTestCase {
    func testFixtureServerListsAndOpensAConversation() async throws {
        let scene = SceneModel()
        let server = try await ConversationUITestFixture.makeServer()
        scene.conversationServer = server
        try await eventually { !server.conversations.isEmpty }
        let summary = try XCTUnwrap(server.conversations.first)
        XCTAssertEqual(summary.title, "Fast input drops")
        XCTAssertEqual(server.usedBaseFolders, ["/tmp/projects"])

        let route = ConversationRoute(serverID: server.serverID, conversationID: summary.id,
                                      baseFolder: summary.baseFolder)
        scene.showConversation(route)
        XCTAssertEqual(scene.path, [.conversation(route)])
        let model = try XCTUnwrap(server.model(for: route))
        await model.activate()
        try await eventually { model.isLive }
        XCTAssertFalse(model.entries.isEmpty)
        XCTAssertTrue(server.model(for: route) === model)
        await scene.closeConversations()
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
        let model = try XCTUnwrap(server.model(for: ConversationRoute(
            serverID: server.serverID, conversationID: nil, baseFolder: "/tmp/projects")))

        model.open("http://localhost:4000/review", fromAgent: true)
        XCTAssertNil(server.presentedPage)
        XCTAssertNotNil(server.openProblem)

        model.open("https://example.com/pull/1", fromAgent: false)
        XCTAssertEqual(server.presentedPage?.url.absoluteString, "https://example.com/pull/1")
        await server.close()
    }

    func testWhatATapCanOpenOnThisDevice() throws {
        let cases: [(String, Bool, CompanionConversationServer.Opening)] = [
            ("https://example.com/issues/1", true, .web),
            ("http://localhost:4000/review", false, .serverPage),
            ("file:///tmp/report.html", false, .serverPage),
            ("file:///tmp/REPORT.HTM", false, .serverPage),
            ("file:///tmp/notes.txt", false, .serverFile),
            ("file:///tmp/shot.png", false, .serverFile),
            ("mailto:someone@example.com", true, .unsupported),
        ]
        for (address, isReachable, expected) in cases {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertEqual(CompanionConversationServer.Opening(url, isReachable: isReachable), expected, address)
        }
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

    func testLeavingAServerClosesItsConversationsAndRemembersThatOneWasWaiting() async throws {
        let scene = SceneModel()
        let server = CompanionConversationServer(serverID: "waiting-server", name: "Server")
        let summary = ConversationSummary(
            id: "c1", title: "Waiting", agent: .scripted, permissions: .ask, baseFolder: "/tmp/a",
            folder: "/tmp/a", state: ConversationState(kind: .waiting, waitingFor: .permission),
            updatedAt: "2026-12-28T00:00:00Z", archived: false)
        await server.follow(ScriptedConversationTransport(
            events: [ConversationSequencedEvent(seq: 1, event: .created(summary))]))
        scene.conversationServer = server
        try await eventually { server.isWaitingForPerson }
        scene.showConversation(ConversationRoute(serverID: server.serverID, conversationID: "c1",
                                                 baseFolder: "/tmp/a"))

        await scene.disconnect()

        XCTAssertNil(scene.conversationServer)
        XCTAssertTrue(scene.path.isEmpty)
        XCTAssertEqual(scene.serversWaitingForPerson, ["waiting-server"])
    }

    func testAServerThatCutsTheStreamNeedsUpdating() async throws {
        let server = CompanionConversationServer(serverID: "old-server", name: "Old")
        await server.prepare(support: RelayConversationSupport(retryDelays: []), open: { use in
            try await use(ClosedStream())
        })
        XCTAssertEqual(server.availability, .needsUpdate)
        XCTAssertNil(server.link)
        XCTAssertNil(server.session)
        await server.close()
    }

    func testAServersTerminalStillAttachesWhileItsConversationsAreActive() async throws {
        let server = CompanionConversationServer(serverID: "shared-server", name: "Server")
        await server.prepare(support: RelayConversationSupport(retryDelays: []), open: { use in
            try await use(HostLosingStream())
        })
        let link = try XCTUnwrap(server.link, "Terminals attach through this link")
        try await eventually { server.listStatus == .live }

        let attached = try await link.withTerminal(clientID: UUID()) { _ in true }

        XCTAssertTrue(attached)
        XCTAssertEqual(server.listStatus, .live)
        await server.close()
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
        try stream.acceptCreate(summary(id: "c1", waitingFor: .message))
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

    func testUnsentTextComesBackWhenTheServerIsSelectedAgain() async throws {
        let drafts = ConversationDrafts()
        let first = CompanionConversationServer(serverID: "kept", name: "Server", drafts: drafts)
        await first.follow(ControlledTransport())
        let new = ConversationRoute.new(serverID: "kept", baseFolder: "/demo")
        let existing = ConversationRoute(serverID: "kept", conversationID: "c1", baseFolder: "/demo")
        try XCTUnwrap(first.model(for: new)).draft = "a new one"
        try XCTUnwrap(first.model(for: existing)).draft = "a reply"
        await first.close()

        let second = CompanionConversationServer(serverID: "kept", name: "Server", drafts: drafts)
        await second.follow(ControlledTransport())
        let resumed = try XCTUnwrap(second.resumedNewConversation())
        XCTAssertEqual(resumed.baseFolder, "/demo")
        XCTAssertEqual(second.model(for: resumed)?.draft, "a new one")
        XCTAssertEqual(second.model(for: existing)?.draft, "a reply")
        await second.close()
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

    func testAFolderCanBeFilteredOrTypedInFull() async throws {
        let browser = ServerFolderBrowser()
        browser.filter(".config")
        XCTAssertEqual(browser.request.filter, ".config")
        browser.go(to: " /srv/work/ ")
        XCTAssertEqual(browser.path, "/srv/work")
        XCTAssertNil(browser.request.filter)
        browser.go(to: "relative")
        XCTAssertEqual(browser.path, "/srv/work")
        XCTAssertNotNil(browser.problem)
    }

    func testEveryNewConversationHasItsOwnPaneWhichItsCreatedConversationReuses() async throws {
        let server = try await ConversationUITestFixture.makeServer()
        let first = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let second = ConversationRoute.new(serverID: server.serverID, baseFolder: "/demo")
        let firstModel = try XCTUnwrap(server.model(for: first))
        server.appeared(firstModel, for: first)

        XCTAssertFalse(try XCTUnwrap(server.model(for: second)) === firstModel)
        XCTAssertTrue(try XCTUnwrap(server.model(for: first)) === firstModel)

        firstModel.onConversationCreated?(summary(id: "created", waitingFor: .message), nil)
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

    func testARowSaysIdleForAFinishedTurnAndWaitingForAQuestion() {
        let finished = summary(id: "c1", waitingFor: .message)
        XCTAssertTrue(CompanionConversationRow.accessibilityLabel(finished).contains("Idle"))
        XCTAssertFalse(CompanionConversationRow.accessibilityLabel(finished).contains("Waiting for you"))

        let asking = summary(id: "c2", waitingFor: .question)
        XCTAssertTrue(CompanionConversationRow.accessibilityLabel(asking).contains("Waiting for you"))
    }

    func testAFinishedTurnIsNotWaitingForThePerson() async throws {
        for (waitingFor, expected) in [(ConversationWaitingFor.message, false), (.question, true)] {
            let server = CompanionConversationServer(serverID: "badge-server", name: "Server")
            await server.follow(ScriptedConversationTransport(events: [ConversationSequencedEvent(
                seq: 1, event: .created(summary(id: "c1", waitingFor: waitingFor)))]))
            try await eventually { !server.conversations.isEmpty }
            XCTAssertEqual(server.isWaitingForPerson, expected)
            await server.close()
        }
    }

    func testNothingConnectsToCheckASuspendedServer() async throws {
        let opens = OSAllocatedUnfairLock(initialState: 0)
        let server = CompanionConversationServer(serverID: "background-server", name: "Server")
        let open: RelayServerOpener = { use in
            opens.withLock { $0 += 1 }
            try await use(ClosedStream())
        }
        await server.suspend()
        await server.prepare(support: RelayConversationSupport(retryDelays: []), open: open)
        XCTAssertEqual(opens.withLock { $0 }, 0)
        XCTAssertEqual(server.availability, .unreachable)

        await server.resume()
        await server.prepare(support: RelayConversationSupport(retryDelays: []), open: open)
        XCTAssertEqual(opens.withLock { $0 }, 1)
        await server.close()
    }

    private func summary(id: String, waitingFor: ConversationWaitingFor) -> ConversationSummary {
        ConversationSummary(
            id: id, title: "Waiting", agent: .scripted, permissions: .ask, baseFolder: "/tmp/a",
            folder: "/tmp/a", state: ConversationState(kind: .waiting, waitingFor: waitingFor),
            updatedAt: "2026-12-28T00:00:00Z", archived: false)
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("condition not met in time") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct ClosedStream: RelayServerByteStream {
    let incoming = AsyncThrowingStream<Data, Error> { $0.finish() }
    func send(_ bytes: Data) async throws {}
}

private final class ControlledTransport: ConversationTransport, Sendable {
    let events: AsyncStream<ConversationTransportEvent>
    let isRelayed = false
    private let writer: AsyncStream<ConversationTransportEvent>.Continuation

    init() {
        (events, writer) = AsyncStream.makeStream(of: ConversationTransportEvent.self)
    }

    func send(_ frame: ConversationFrame) async throws {}

    func report(_ event: ConversationTransportEvent) { writer.yield(event) }
}

/// A conversation host that answers every request and can be lost.
private final class HostLosingStream: RelayServerByteStream, Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let writer: AsyncThrowingStream<Data, Error>.Continuation
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var hellos: Int { count.withLock { $0 } }
    var lists: Int { listCount.withLock { $0 } }
    private let listCount = OSAllocatedUnfairLock(initialState: 0)
    private let listIsTruncated: Bool

    var listFails: Bool {
        get { failing.withLock { $0 } }
        set { failing.withLock { $0 = newValue } }
    }
    private let failing: OSAllocatedUnfairLock<Bool>
    private let folders = OSAllocatedUnfairLock<String?>(initialState: nil)
    var unansweredFolders: String? { folders.withLock { $0 } }
    private let creating = OSAllocatedUnfairLock<String?>(initialState: nil)
    var unansweredCreate: String? { creating.withLock { $0 } }

    func acceptCreate(_ summary: ConversationSummary) throws {
        guard let id = unansweredCreate else { return }
        let json = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        reply(.ok, #"{"id":"\#(id)","result":{"summary":\#(json)}}"#)
    }

    func refuseCreate() {
        guard let id = unansweredCreate else { return }
        reply(.error, #"{"id":"\#(id)","code":"invalid","message":"No room."}"#)
    }

    private let features: [String]
    private let catalogue: ConversationCatalogue?
    private let routeCarriesFeatures: Bool
    private let received = OSAllocatedUnfairLock(initialState: [(kind: UInt8, payload: Data)]())
    private let partsSent = OSAllocatedUnfairLock(initialState: 0)

    var kinds: [UInt8] { received.withLock { $0.map(\.kind) } }
    var answers: [Data] {
        received.withLock { $0.filter { $0.kind == ConversationRequestKind.answer.rawValue }.map(\.payload) }
    }
    var catalogueFrames: Int { partsSent.withLock { $0 } }

    init(listIsTruncated: Bool = false, listFails: Bool = false, features: [String] = [],
         catalogue: ConversationCatalogue? = nil, routeCarriesFeatures: Bool = true) {
        self.routeCarriesFeatures = routeCarriesFeatures
        self.features = features
        self.catalogue = catalogue
        self.listIsTruncated = listIsTruncated
        failing = OSAllocatedUnfairLock(initialState: listFails)
        (incoming, writer) = AsyncThrowingStream.makeStream(of: Data.self)
    }

    func send(_ bytes: Data) async throws {
        struct Request: Decodable { let id: String }
        let id = try JSONDecoder().decode(Request.self, from: bytes.dropFirst(5)).id
        received.withLock { $0.append((bytes.first ?? 0, Data(bytes.dropFirst(5)))) }
        if bytes.first == ConversationRequestKind.catalogue.rawValue, let catalogue {
            let whole = try ConversationFrameCodec.frame(.ok, ConversationOkReply(id: id, result: catalogue))
            let parts = try ConversationFrameCodec.split(whole, key: id)
            partsSent.withLock { $0 = parts.count }
            for part in parts { writer.yield(try ConversationFrameCodec.encode(part)) }
        } else if bytes.first == ConversationRequestKind.hello.rawValue {
            count.withLock { $0 += 1 }
            let listed = String(decoding: try JSONEncoder().encode(features), as: UTF8.self)
            reply(.helloOk, #"{"id":"\#(id)","protocol":1,"agents":[],"features":\#(listed)\#(routeCarriesFeatures ? #","routeFeatures":"# + listed : "")}"#)
        } else if bytes.first == ConversationRequestKind.list.rawValue {
            listCount.withLock { $0 += 1 }
            if listFails {
                reply(.error, #"{"id":"\#(id)","code":"invalid","message":"No list today."}"#)
                return
            }
            reply(.ok, #"{"id":"\#(id)","result":{"conversations":[],"truncated":\#(listIsTruncated)}}"#)
        } else if bytes.first == ConversationRequestKind.options.rawValue {
            reply(.ok, #"{"id":"\#(id)","result":{"agents":[],"profiles":[],"defaults":{"agent":"claude"},"models":[],"reasonings":[]}}"#)
        } else if bytes.first == ConversationRequestKind.create.rawValue {
            creating.withLock { $0 = id }
        } else if bytes.first == ConversationRequestKind.send.rawValue {
            reply(.ok, #"{"id":"\#(id)","result":{"messageId":"m1"}}"#)
        } else if bytes.first == ConversationRequestKind.folders.rawValue {
            folders.withLock { $0 = id }
        } else {
            reply(.ok, #"{"id":"\#(id)","result":{}}"#)
        }
    }

    func loseHost() {
        if let id = unansweredFolders {
            reply(.error, #"{"id":"\#(id)","code":"internal","message":"The conversation service stopped."}"#)
        }
        reply(.error, #"{"id":"","code":"internal","message":"The conversation service stopped."}"#)
    }

    private func reply(_ kind: ConversationReplyKind, _ json: String) {
        let payload = Data(json.utf8)
        var length = UInt32(payload.count).bigEndian
        writer.yield(Data([kind.rawValue]) + withUnsafeBytes(of: &length) { Data($0) } + payload)
    }
}
