@testable import MyTermCore
import XCTest
@testable import MyTermUI

@MainActor
final class ConversationViewModelOfflineTests: ConversationViewModelTestCase {
    private var opened: [(URL, Bool)] = []

    private func make(upTo sequence: Int = .max, conversation: String? = "conv-1",
                      elsewhere: String? = nil, startFolder: String? = nil) async throws -> (ConversationViewModel, ScriptedConversationTransport) {
        var events = try fixture().filter { $0.seq <= sequence }
        if let startFolder, case .created(var summary) = events[0].event {
            summary.startFolder = startFolder
            events[0].event = .created(summary)
        }
        let transport = ScriptedConversationTransport(events: events)
        let session = ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac))
        let model = ConversationViewModel(
            session: session, conversationID: conversation, baseFolder: "/tmp/projects", serverName: "Studio",
            openURL: { [weak self] url, fromAgent in self?.opened.append((url, fromAgent)) },
            pickFolderElsewhere: { elsewhere })
        await model.activate()
        if conversation != nil { try await until { model.isLive } }
        return (model, transport)
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    func testAWorkGroupOpensAndCloses() async throws {
        let (model, _) = try await make()
        XCTAssertFalse(model.openGroups.contains("t1"))
        model.toggleGroup("t1")
        XCTAssertTrue(model.openGroups.contains("t1"))
        model.toggleGroup("t1")
        XCTAssertFalse(model.openGroups.contains("t1"))
    }

    func testDetailIsFetchedOnFirstOpenOnlyAndAgainForRaw() async throws {
        let (model, transport) = try await make()
        XCTAssertNil(model.detail(for: "i3"))
        await model.toggleItem("i3")
        guard case .loaded(_, let raw) = model.detail(for: "i3") else { return XCTFail("not loaded") }
        XCTAssertFalse(raw)
        await model.toggleItem("i3")
        await model.toggleItem("i3")
        var requests = await transport.requests(of: .itemDetail)
        XCTAssertEqual(requests.count, 1)
        await model.setRaw(true, item: "i3")
        guard case .loaded(_, let loadedRaw) = model.detail(for: "i3") else { return XCTFail("not loaded") }
        XCTAssertTrue(loadedRaw)
        requests = await transport.requests(of: .itemDetail)
        XCTAssertEqual(requests.count, 2)
    }

    private func output(_ model: ConversationViewModel, _ item: String) -> ConversationJSON? {
        if case .loaded(let result, _) = model.detail(for: item) { result.output } else { nil }
    }

    private let inputOnly = ConversationItemDetailResult(item: "i3", input: .string("cargo test"))

    private let finished = ConversationItemDetailResult(
        item: "i3", input: .string("cargo test"), output: .string("3 passed"))

    private let completion = ConversationEvent.itemCompleted(
        .init(item: "i3", status: .ok, headline: "Ran cargo test"))

    func testAnOpenRowIsFetchedAgainWhenItsToolCompletes() async throws {
        let (model, transport) = try await make(upTo: 16)
        await transport.setDetail(inputOnly)
        await model.toggleItem("i3")
        XCTAssertNil(output(model, "i3"))
        await transport.setDetail(finished)
        try await transport.append(completion)
        try await until { model.staleOpenItems == ["i3"] }
        await model.refetchStaleDetails()
        XCTAssertEqual(output(model, "i3"), .string("3 passed"))
        XCTAssertTrue(model.staleOpenItems.isEmpty)
        let requests = await transport.requests(of: .itemDetail)
        XCTAssertEqual(requests.count, 2)
    }

    func testAClosedRowIsFetchedAgainWhenReopenedAfterItsToolCompletes() async throws {
        let (model, transport) = try await make(upTo: 16)
        await transport.setDetail(inputOnly)
        await model.toggleItem("i3")
        await model.toggleItem("i3")
        await transport.setDetail(finished)
        try await transport.append(completion)
        try await until { model.timeline?.staleDetails.contains("i3") == true }
        XCTAssertTrue(model.staleOpenItems.isEmpty)
        await model.toggleItem("i3")
        XCTAssertEqual(output(model, "i3"), .string("3 passed"))
        let requests = await transport.requests(of: .itemDetail)
        XCTAssertEqual(requests.count, 2)
    }

    func testADetailFetchedAfterCompletionIsNotFetchedAgain() async throws {
        let (model, transport) = try await make()
        await model.toggleItem("i3")
        await model.toggleItem("i3")
        await model.toggleItem("i3")
        XCTAssertTrue(model.staleOpenItems.isEmpty)
        let requests = await transport.requests(of: .itemDetail)
        XCTAssertEqual(requests.count, 1)
    }

    func testADetailThatCannotBeFetchedSaysSoAndCanBeRetried() async throws {
        let (model, transport) = try await make()
        await transport.disconnect()
        try await until { !model.isConnected }
        await model.toggleItem("i3")
        guard case .failed(let message) = model.detail(for: "i3") else { return XCTFail("should have failed") }
        XCTAssertFalse(message.isEmpty)
        await transport.reconnect()
        try await until { model.isLive }
        await model.loadDetail("i3")
        guard case .loaded = model.detail(for: "i3") else { return XCTFail("not loaded") }
    }

    func testTheComposerNeedsTextAndAConnection() async throws {
        let (model, transport) = try await make()
        XCTAssertNil(model.composerDisabledReason)
        XCTAssertFalse(model.canSend)
        model.draft = "  \n"
        XCTAssertFalse(model.canSend)
        model.draft = "Again"
        XCTAssertTrue(model.canSend)
        await transport.disconnect()
        try await until { !model.isConnected }
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(model.composerDisabledReason, "Can't send while reconnecting")
    }

    func testAMessageWithoutAReplyIsNotSentAgain() async throws {
        let (model, transport) = try await make()
        await transport.dropReply(to: .send)
        model.draft = "Run it"
        let sending = Task { await model.send() }
        try await until { model.entries.contains { $0.id == "message:scripted-1" } }
        await transport.disconnect()
        await sending.value
        await transport.reconnect()
        try await until { model.isLive }
        let requests = await transport.requests(of: .send)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(model.draft, "")
    }

    func testBeforeTheFirstMessageEveryChoiceIsAPicker() async throws {
        let (model, _) = try await make(conversation: nil)
        XCTAssertEqual(model.chips.map(\.kind), [.agent, .profile, .model, .reasoning, .permissions])
        XCTAssertTrue(model.chips.allSatisfy(\.isPicker))
        await model.choose(.model, "script-2")
        XCTAssertEqual(model.chips.first { $0.kind == .model }?.value, "Script 2")
    }

    func testAfterTheFirstMessageAgentAndProfileAreOneLabel() async throws {
        let (model, transport) = try await make(conversation: nil)
        model.draft = "Start"
        await model.send()
        XCTAssertNotNil(model.conversationID)
        try await until { model.isLive }
        XCTAssertEqual(model.chips.map(\.kind), [.identity, .model, .reasoning, .permissions])
        XCTAssertEqual(model.chips.map(\.isPicker), [false, true, true, true])
        let creates = await transport.requests(of: .create)
        XCTAssertEqual(creates.count, 1)
        await model.choose(.model, "script-2")
        let changes = await transport.requests(of: .setModel)
        XCTAssertEqual(changes.count, 1)
    }

    func testArtifactsAreGroupedByKind() async throws {
        let (model, _) = try await make()
        XCTAssertEqual(model.artifacts.map(\.title), ["Pull requests", "Opened by the agent"])
        XCTAssertEqual(model.artifactCount, 2)
    }

    func testAGivenUpConversationSaysSoInTheStateLineAndLists() async throws {
        let gaveUp = ConversationState(kind: .waiting, waitingFor: .message,
                                       headline: ConversationState.couldNotResumeHeadline)
        XCTAssertEqual(ConversationWording.stateDetail(gaveUp), "The agent could not be resumed")
        XCTAssertEqual(ConversationWording.stateDescription(gaveUp),
                       "Waiting for you · The agent could not be resumed")
        var summary = ConversationSummary(id: "c", title: "Fix input", agent: .claude, baseFolder: "/tmp",
                                          folder: "/tmp", updatedAt: "")
        summary.state = gaveUp
        XCTAssertEqual(ConversationListRow.accessibilityLabel(summary),
                       "Fix input, Waiting for you · The agent could not be resumed, Claude")

        let (model, transport) = try await make()
        try await transport.append(.stateChanged(gaveUp))
        try await until { model.state.couldNotResume }
        XCTAssertEqual(model.stateLine, .state(gaveUp))
        XCTAssertEqual(model.stateLineText, "Waiting for you · The agent could not be resumed")
    }

#if os(macOS)
    func testSelectAllInAnAnswerSelectsAllOfIt() throws {
        let text = ConversationAttributedText().answer(ConversationMarkdown.blocks(markdown))
        let view = ConversationNSTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        view.show(text)
        view.selectAll(nil)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: text.length))
        view.show(ConversationAttributedText().answer(ConversationMarkdown.blocks(markdown + " More.")))
        XCTAssertEqual(view.selectedRange().length, text.length, "a growing answer keeps the selection")
    }
#endif

    func testFileLinksAndFileArtifactsReachTheFileHook() async throws {
        let (model, transport) = try await make()
        var files: [String] = []
        model.openFile = { files.append($0) }
        let address = "file:///tmp/out/a%20b.html"
        let blocks = ConversationMarkdown.blocks("Screenshots and examples\n\n" + address)
        let text = ConversationAttributedText().answer(blocks)
        XCTAssertTrue(text.string.hasSuffix(address))
        XCTAssertNil(link(in: ConversationAttributedText(linksFiles: false).answer(blocks), over: address))
        model.open(try XCTUnwrap(link(in: text, over: address)), fromAgent: false)
        XCTAssertEqual(files, ["/tmp/out/a b.html"])
        XCTAssertTrue(opened.isEmpty)
        model.open(URL(filePath: "/tmp/plan.html"), fromAgent: true)
        XCTAssertEqual(opened.count, 1, "a page the agent opened still goes to the browser")

        try await transport.append(.artifactAdded(.init(
            artifact: "f1", kind: .file, url: "file:///tmp/out/a%20b.html", path: "/tmp/out/a b.html")))
        try await until { model.artifacts.contains { $0.title == "Files" } }
        let artifact = try XCTUnwrap(model.artifacts.first { $0.title == "Files" }?.artifacts.first)
        let file = ConversationFile(artifact)
        XCTAssertEqual(file.name, "a b.html")
        XCTAssertEqual(file.folder, "/tmp/out/")
        XCTAssertEqual(file.symbol, "globe")
    }

    func testATablesColumnsWrapBetweenWordsAndFitTheWidth() throws {
        let long = "a column that is long enough to need several lines when there is little room for it"
        let text = ConversationAttributedText().answer(
            ConversationMarkdown.blocks("| Cost | Notes |\n|---|---|\n| 1,204 | \(long) |"))
        let style = try XCTUnwrap(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let table = try XCTUnwrap((style.textBlocks.last as? NSTextTableBlock)?.table as? ConversationTextTable)
        XCTAssertEqual(table.columns(fitting: 2_000), table.natural)
        let squeezed = table.columns(fitting: 300)
        XCTAssertEqual(squeezed[0], table.natural[0], "the short column keeps its line")
        XCTAssertLessThan(squeezed[1], table.natural[1])
        for width in [CGFloat(60), 300, 2_000] {
            XCTAssertLessThanOrEqual(ConversationTextMeasure.size(text, width: width).width, width)
        }
        XCTAssertGreaterThan(ConversationTextMeasure.size(text, width: 300).height,
                             ConversationTextMeasure.size(text, width: 2_000).height)
        #if os(macOS)
        let view = ConversationNSTextView.make()
        view.frame = NSRect(x: 0, y: 0, width: 2_000, height: 400)
        view.show(text)
        view.selectAll(nil)
        view.setFrameSize(NSSize(width: 300, height: 400))
        let shown = try XCTUnwrap(view.textStorage?.attribute(.paragraphStyle, at: 0, effectiveRange: nil)
            as? NSParagraphStyle)
        XCTAssertEqual(shown.textBlocks.last?.contentWidth, squeezed[0])
        XCTAssertEqual(view.selectedRange().length, text.length, "resizing keeps the selection")
        #endif
    }

    func testOtherSchemesReachOnlyAHostThatHandlesThemAndOnlyFromAClick() async throws {
        let (model, _) = try await make()
        model.handlesAnyLink = true
        model.open("mailto:a@example.com", fromAgent: false)
        model.open("myterm://run", fromAgent: true)
        XCTAssertEqual(opened.map(\.0.scheme), ["mailto"])
    }

    func testAStateTheServerCouldNotSaveIsStillShown() async throws {
        let (model, transport) = try await make()
        try await transport.append(.stateChanged(.init(kind: .working)))
        try await until { model.isWorking }
        try await transport.push(.stateChanged(.init(kind: .waiting, waitingFor: .message)))
        try await until { !model.isWorking }
    }

    func testTheStateLineSpeaksOnlyWhenItHasSomethingToSay() async throws {
        let (new, _) = try await make(conversation: nil)
        XCTAssertNil(new.stateLine)

        let (unstarted, _) = try await make(upTo: 1)
        XCTAssertNil(unstarted.stateLine, "nothing has run")

        let (finished, transport) = try await make()
        XCTAssertEqual(finished.stateLine, .state(.idle))

        try await transport.append(.stateChanged(.init(kind: .working, headline: "Run tests")))
        try await until { finished.isWorking }
        finished.noteWorking()
        XCTAssertEqual(finished.stateLine, .state(.init(kind: .working, headline: "Run tests")))
        XCTAssertNotNil(finished.workingSince)

        let asking = ConversationState(kind: .waiting, waitingFor: .question)
        try await transport.append(.stateChanged(asking))
        try await until { !finished.isWorking }
        finished.noteWorking()
        XCTAssertEqual(finished.stateLine, .state(asking))
        XCTAssertNil(finished.workingSince)

        await transport.disconnect()
        try await until { !finished.isConnected }
        guard case .connection = finished.stateLine else { return XCTFail("a lost connection is worth saying") }
    }

    func testMyTermsMessageIsANoteAndNotAPersonsMessage() async throws {
        let (model, transport) = try await make(upTo: 1)
        let author = ConversationAuthor(clientId: "myterm-server", name: "MyTerm", kind: .server)
        try await transport.append(.userMessage(.init(
            message: "s1", text: "The agent was cut off.", author: author, delivery: .delivered)))
        try await until { !model.entries.isEmpty }
        guard case .userMessage(let note) = try XCTUnwrap(model.transcript.last) else { return XCTFail("no note") }
        XCTAssertTrue(note.isFromMyTerm)
        XCTAssertEqual(ConversationWording.myTermNoteTitle(note.delivery), "MyTerm resumed this session")
        XCTAssertNotEqual(ConversationWording.myTermNoteTitle(.undelivered), "MyTerm resumed this session")
        XCTAssertFalse(model.offersSteer(from: note))
        XCTAssertFalse(model.openNotes.contains("s1"))
        model.toggleNote("s1")
        XCTAssertTrue(model.openNotes.contains("s1"))
    }

    func testTheStartFolderComesFromTheSummary() async throws {
        // A pane that did not create the conversation, as after a restart or on another client.
        let (model, _) = try await make(startFolder: "/tmp/projects/demo")
        XCTAssertNil(model.picks.project)
        try await until { model.originFolder == "/tmp/projects/demo" }
    }

    private nonisolated static func codexOptions(profile: String) -> ConversationOptionsResult {
        ConversationOptionsResult(
            agents: [ConversationAgentInfo(agent: .codex, available: true)],
            profiles: [ConversationChoice(id: "a", label: "A"), ConversationChoice(id: "b", label: "B")],
            defaults: .init(agent: .codex, profile: profile, permissions: .ask),
            models: [], reasonings: [])
    }

    /// A new conversation's first message, held for profile a's list.
    private func heldFirstMessage(backoff: Duration) async throws
        -> (ConversationViewModel, RefusingTransport, Task<Void, Never>) {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 }, options: { _ in Self.codexOptions(profile: "a") })
        await transport.setCatalogue(ConversationCatalogue(agent: .codex, state: .loading))
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", openURL: { _, _ in }, pickFolderElsewhere: { nil })
        model.catalogueBackoff = backoff
        model.unifiedSkillTrigger = true
        await model.activate()
        model.draft = "/ping"
        let sending = Task { await model.send() }
        try await until { model.heldMessage == "/ping" }
        return (model, transport, sending)
    }

    private func assertTakenBack(_ model: ConversationViewModel, _ transport: RefusingTransport) async {
        XCTAssertEqual(model.draft, "/ping")
        XCTAssertNil(model.heldMessage)
        XCTAssertFalse(model.isSending)
        let creates = await transport.count(.create)
        let sends = await transport.count(.send)
        XCTAssertEqual(creates, 0)
        XCTAssertEqual(sends, 0)
    }

    func testAHeldMessageIsTakenBackWhenItsListIsNoLongerWanted() async throws {
        let (model, transport, sending) = try await heldFirstMessage(backoff: .milliseconds(100))
        await transport.answerOptions(with: Self.codexOptions(profile: "b"))
        await model.refreshOptions()
        await sending.value
        await assertTakenBack(model, transport)
    }

    func testAnotherChoicesListDoesNotSendAHeldMessage() async throws {
        let (model, transport, sending) = try await heldFirstMessage(backoff: .milliseconds(1))
        try await until { model.heldProblem != nil }
        await transport.answerOptions(with: Self.codexOptions(profile: "b"))
        await model.refreshOptions()
        await transport.setCatalogue(ConversationCatalogue(agent: .codex, state: .ready))
        await model.loadCatalogue()
        await sending.value
        await assertTakenBack(model, transport)
    }

    func testAMessageTooLargeToSendCreatesNothing() async throws {
        let (model, transport) = try await make(conversation: nil)
        let text = String(repeating: "a", count: ConversationProtocol.maximumPayloadLength)
        model.draft = text
        await model.send()
        XCTAssertNil(model.conversationID)
        XCTAssertEqual(model.draft, text)
        XCTAssertNotNil(model.actionError)
        let creates = await transport.requests(of: .create)
        XCTAssertTrue(creates.isEmpty)
    }

    func testAnAgentThatDidNotAnswerGetsNoOtherAgentsDefaults() async throws {
        let (model, transport) = try await make(conversation: nil)
        await model.choose(.agent, "claude")
        XCTAssertEqual(model.agent, .claude)
        XCTAssertNil(model.currentModel)
        XCTAssertNil(model.chips.first { $0.kind == .profile })
        model.draft = "Start"
        await model.send()
        let creates = await transport.requests(of: .create)
        let body = try JSONDecoder().decode(ConversationRequest.Create.self, from: creates[0].payload)
        XCTAssertNil(body.model)
        XCTAssertNil(body.profile)
    }

    func testNothingIsSentBeforeTheChoicesArrive() async throws {
        let (model, transport) = try await make(conversation: nil)
        await transport.dropReply(to: .options)
        let loading = Task { await model.choose(.agent, "claude") }
        try await until { model.picks.agent == .claude }
        model.draft = "Start"
        XCTAssertFalse(model.canSend)
        await transport.disconnect()
        await loading.value
    }

    func testAPaneAsksForTheChoicesAgainWhenItReappears() async throws {
        let (model, transport) = try await make(conversation: nil)
        await model.ensureOptions()
        var requests = await transport.requests(of: .options)
        XCTAssertEqual(requests.count, 1)
        await model.activate()
        requests = await transport.requests(of: .options)
        XCTAssertEqual(requests.count, 2)
    }

    func testAFailedRefreshKeepsTheListOnScreen() async throws {
        let (model, transport) = try await make(conversation: nil)
        let chips = model.chips
        await transport.answerWithError(to: .options, code: .internalError)
        await model.refreshOptions()
        XCTAssertEqual(model.chips, chips)
        XCTAssertNil(model.optionsError)
        model.draft = "Start"
        XCTAssertTrue(model.canSend)
    }

    func testAWaitForAConnectionEndsWhenCancelled() async throws {
        let transport = ScriptedConversationTransport(events: try fixture())
        await transport.dropReply(to: .hello)
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test", kind: .mac)),
            baseFolder: "/tmp", openURL: { _, _ in }, pickFolderElsewhere: { nil })
        let waiting = Task { await model.activate() }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        await waiting.value
    }

    func testABlockedTurnCanStillBeInterrupted() async throws {
        let (model, transport) = try await make(upTo: 14)
        XCTAssertTrue(model.canInterrupt)
        await model.interrupt()
        let requests = await transport.requests(of: .interrupt)
        XCTAssertEqual(requests.count, 1)
        let (finished, _) = try await make()
        XCTAssertFalse(finished.canInterrupt)
    }

    func testTheColumnFillsThePaneUnlessAReadingWidthIsAskedFor() async throws {
        let (model, _) = try await make()
        XCTAssertEqual(model.columnWidth, .infinity)
        XCTAssertEqual(model.bubbleWidth(pane: 1000), 700)
        model.usesReadingWidth = true
        XCTAssertEqual(model.columnWidth, 720)
        XCTAssertEqual(model.bubbleWidth(pane: 1000), 504, accuracy: 0.001)
    }

    func testTheArtifactsPanelStaysWithinThePane() async throws {
        let (model, _) = try await make()
        var remembered: [Double] = []
        model.onArtifactsWidthChanged = { remembered.append($0) }
        XCTAssertEqual(model.artifactsPanelWidth(pane: 1000), 300)
        model.resizeArtifacts(to: 100, pane: 1000)
        XCTAssertEqual(model.artifactsWidth, 220)
        model.resizeArtifacts(to: 900, pane: 1000)
        XCTAssertEqual(model.artifactsWidth, 600)
        // A narrower pane shows less without forgetting the width, and the conversation keeps 320.
        XCTAssertEqual(model.artifactsPanelWidth(pane: 600), 279)
        XCTAssertEqual(model.artifactsPanelWidth(pane: 500), 179)
        XCTAssertEqual(model.artifactsWidth, 600)
        XCTAssertEqual(remembered.last, 600)
    }

    func testArtifactSearchMatchesEveryWordAndCounts() async throws {
        let (model, transport) = try await make()
        try await transport.append(.artifactAdded(.init(
            artifact: "f1", kind: .file, url: "file:///tmp/out/R%C3%A9sum%C3%A9.html",
            path: "/tmp/out/R\u{e9}sum\u{e9}.html")))
        try await until { model.artifactCount == 3 }
        XCTAssertEqual(model.artifactCountText, "3")
        model.artifactSearch = "resume FILE"
        XCTAssertEqual(model.filteredArtifacts.map(\.title), ["Files"])
        XCTAssertEqual(model.artifactCountText, "1 of 3")
        model.artifactSearch = "resume nothing"
        XCTAssertTrue(model.filteredArtifacts.isEmpty)
        XCTAssertEqual(model.artifactCountText, "0 of 3")
    }

    func testEscapeClearsTheSearchThenClosesThePanel() async throws {
        let (model, _) = try await make()
        XCTAssertFalse(model.focusArtifactSearch())
        XCTAssertFalse(model.escapeArtifacts())
        model.isShowingArtifacts = true
        XCTAssertTrue(model.focusArtifactSearch())
        model.artifactSearch = "pull"
        XCTAssertTrue(model.escapeArtifacts())
        XCTAssertEqual(model.artifactSearch, "")
        XCTAssertTrue(model.isShowingArtifacts)
        XCTAssertTrue(model.escapeArtifacts())
        XCTAssertFalse(model.isShowingArtifacts)
    }

    func testAGroupsAnswersAreTakenBeforeTheFirstIsSent() async throws {
        let transport = try RefusingTransport(log: fixture())
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            conversationID: "conv-1", baseFolder: "/tmp/projects", openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        await model.activate()
        try await until { model.isLive }
        for (index, id) in ["g1", "g2"].enumerated() {
            try await transport.append(.promptRequested(ConversationPrompt(
                prompt: id, turn: "t2", kind: .question, title: id,
                options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")],
                blocking: true, group: "g", index: index, count: 2)))
        }
        try await until { model.timeline?.promptGroup("g")?.prompts.count == 2 }
        let group = try XCTUnwrap(model.timeline?.promptGroup("g"))
        model.select("a", in: group.prompts[0].request)
        model.select("a", in: group.prompts[1].request)
        model.promptNotes["g2"] = ["a": "as checked"]
        await transport.holdNextAnswer()
        let submitting = Task { await model.submit(group) }
        for _ in 0..<400 {
            if await transport.isHoldingAnswer { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.isSubmitting(group))
        model.select("b", in: group.prompts[1].request)
        model.promptNotes["g2"] = ["a": String(repeating: "x", count: 2001)]
        await transport.releaseAnswer()
        await submitting.value
        let sent = try await transport.sentAnswers()
        XCTAssertEqual(sent.map(\.prompt), ["g1", "g2"])
        XCTAssertEqual(sent.last?.decision, .question(choices: ["a"], text: nil, notes: ["a": "as checked"]))
        XCTAssertFalse(model.isSubmitting(group))
    }

    func testAFileOnAnotherMachineIsNotOpened() async throws {
        let (model, _) = try await make()
        var files: [String] = []
        model.openFile = { files.append($0) }
        model.open("file://other-machine/tmp/report.md", fromAgent: false)
        XCTAssertEqual(files, [])
        XCTAssertNotNil(model.actionError)
        model.open("file:///tmp/report.md", fromAgent: false)
        model.open("file://localhost/tmp/report.md", fromAgent: false)
        XCTAssertEqual(files, ["/tmp/report.md", "/tmp/report.md"])
    }

    func testBothFoldersReachTheTerminalHookAfterSetupMovesTheAgent() async throws {
        let (model, transport) = try await make(conversation: nil, startFolder: "/tmp/projects/demo")
        var asked: [String] = []
        model.openTerminalInFolder = { asked.append($0) }
        await pick("/tmp/projects/demo", in: model)
        model.draft = "Start"
        await model.send()
        try await until { model.isLive }
        try await transport.append(.statusChanged(.init(worktree: "fix-input", folder: "/tmp/worktrees/fix-input")))
        try await until { model.workingFolder == "/tmp/worktrees/fix-input" }
        let status = try XCTUnwrap(model.status)
        for path in ConversationStatusStrip.items(status, origin: model.originFolder, folder: model.workingFolder)
            .compactMap(\.path) {
            model.openTerminalInFolder?(path)
        }
        XCTAssertEqual(asked, ["/tmp/projects/demo", "/tmp/worktrees/fix-input"])
    }

    func testAShorterTranscriptKeepsFollowing() async throws {
        let (model, _) = try await make()
        model.scrollChanged(offset: 30, contentHeight: 608, viewportHeight: 578)
        // What the scroll view reports as the queue takes some of its height.
        model.scrollChanged(offset: 98, contentHeight: 608, viewportHeight: 510)
        model.scrollChanged(offset: 30, contentHeight: 608, viewportHeight: 510)
        XCTAssertTrue(model.isPinnedToBottom)
        model.scrollChanged(offset: 98, contentHeight: 608, viewportHeight: 510)
        model.scrollChanged(offset: 60, contentHeight: 608, viewportHeight: 510)
        XCTAssertFalse(model.isPinnedToBottom)
    }

    func testOnlyScrollingUpUnpinsTheTranscript() async throws {
        let (model, _) = try await make()
        model.scrollChanged(offset: 600, contentHeight: 1000, viewportHeight: 400)
        XCTAssertTrue(model.isPinnedToBottom)
        model.scrollChanged(offset: 600, contentHeight: 1200, viewportHeight: 400)
        XCTAssertTrue(model.isPinnedToBottom, "an answer growing is not the person scrolling")
        model.scrollChanged(offset: 300, contentHeight: 1200, viewportHeight: 400)
        XCTAssertFalse(model.isPinnedToBottom)
        model.scrollChanged(offset: 800, contentHeight: 1200, viewportHeight: 400)
        XCTAssertTrue(model.isPinnedToBottom)
        model.scrollChanged(offset: 300, contentHeight: 1200, viewportHeight: 400)
        model.jumpToLatest()
        XCTAssertTrue(model.isPinnedToBottom)
    }

    func testOnlyPagesOpenedWhileWatchingOpenThemselves() async throws {
        let (model, transport) = try await make()
        model.autoOpensAgentPages = true
        model.syncAgentPages()
        XCTAssertTrue(opened.isEmpty, "history is not reopened")
        try await transport.append(.openRequested(.init(open: "o2", url: "http://localhost:1/plan")))
        try await until { model.openRequestIDs.contains("o2") }
        model.syncAgentPages()
        model.syncAgentPages()
        XCTAssertEqual(opened.map(\.0.absoluteString), ["http://localhost:1/plan"])
        XCTAssertEqual(opened.map(\.1), [true])
    }

    func testOtherSchemesAreNeverHandedToTheHost() async throws {
        let (model, _) = try await make()
        model.open("myterm://run", fromAgent: true)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertNotNil(model.actionError)
    }

    func testThePickerFiltersFoldersAndMovesWithTheArrows() async throws {
        let (model, _) = try await make(conversation: nil, elsewhere: "/srv/other")
        model.usedFolders = [.init(path: "/tmp/projects/demo"), .init(path: "/tmp/projects/older")]
        await model.showProjectPicker()
        XCTAssertEqual(model.pickerRows.map(\.id), [
            "folder:/tmp/projects/demo", "folder:/tmp/projects/website", "used:/tmp/projects/older",
            "elsewhere",
        ])
        model.moveHighlight(by: -1)
        XCTAssertEqual(model.highlightedRow, 2)
        model.moveHighlight(by: 1)
        XCTAssertEqual(model.highlightedRow, 0)
        model.folderFilter = "web"
        await model.loadFolders()
        await model.chooseHighlighted()
        XCTAssertEqual(model.browsedFolder, "/tmp/projects/website")
        XCTAssertEqual(model.folderFilter, "")
        XCTAssertTrue(model.isShowingProjectPicker)
        XCTAssertNil(model.picks.project)
        await model.choose(.elsewhere)
        XCTAssertFalse(model.isShowingProjectPicker)
        XCTAssertEqual(model.picks.project, "/srv/other")
    }

    private func until(count expected: Int, of kind: ConversationRequestKind,
                       on transport: RefusingTransport) async throws {
        for _ in 0..<400 {
            if await transport.count(kind) == expected { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    func testASecondMessageWaitsForTheFirstToSettle() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, sendError: .internalError)
        let model = await model(over: transport)
        await transport.holdNextSend()
        model.draft = "Start"
        let first = Task { await model.send() }
        try await until(count: 1, of: .send, on: transport)
        model.draft = "And then"
        XCTAssertFalse(model.canSend)
        await model.send()
        let sends = await transport.count(.send)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(model.draft, "And then", "what was typed meanwhile is kept")
        try await transport.releaseHeld()
        await first.value
        XCTAssertTrue(model.canSend)
    }

    func testAnotherMessageBeingRefusedDoesNotDecideTheFirstOnes() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, sendError: .internalError)
        let model = await model(over: transport)
        await transport.holdNextSend()
        model.draft = "Start"
        let first = Task { await model.send() }
        try await until(count: 1, of: .send, on: transport)
        let conversation = try XCTUnwrap(model.conversationID)
        let tooLarge = String(repeating: "a", count: ConversationProtocol.maximumPayloadLength)
        do {
            try await model.session.send(tooLarge, to: conversation)
            XCTFail("An oversized message was accepted")
        } catch {
            XCTAssertEqual(error as? ConversationSessionError, .messageTooLarge)
        }
        try await transport.releaseHeld()
        await first.value
        XCTAssertFalse(model.choicesAreOpen)
        XCTAssertEqual(model.draft, "")
    }

    func testWithNoSetupScriptThereIsNoWorktreeToAskFor() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(worktree: nil) })
        let model = await model(over: transport)
        model.settingsDefaults = { _ in .init(worktree: true) }
        model.setWorktree(true)
        XCTAssertFalse(model.offersWorktree)
        XCTAssertFalse(model.usesWorktree)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertNotEqual(body.worktree, true)

        let (scripted, _) = try await make(conversation: nil)
        XCTAssertTrue(scripted.offersWorktree)
    }

    func testNothingIsSentUntilTheChoicesLoadSuccessfully() async throws {
        let (model, transport) = try await make(conversation: nil)
        await transport.answerWithError(to: .options, code: .internalError)
        await model.choose(.agent, "claude")
        model.draft = "Start"
        XCTAssertNotNil(model.optionsError)
        XCTAssertFalse(model.canSend)
        await model.loadOptions()
        XCTAssertNil(model.optionsError)
        XCTAssertTrue(model.canSend)
    }

    func testChoicesCannotChangeWhileTheConversationIsBeingCreated() async throws {
        let (model, transport) = try await make(conversation: nil)
        await transport.dropReply(to: .create)
        model.draft = "Start"
        let sending = Task { await model.send() }
        try await until { model.isCreating }
        await model.choose(.model, "script-2")
        model.setWorktree(true)
        XCTAssertNil(model.picks.model)
        XCTAssertNil(model.picks.worktree)
        await transport.disconnect()
        await sending.value
    }

    func testAnOlderAnswerForTheSameChoicesIsIgnored() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 })
        let model = await model(over: transport)
        await transport.holdNextOptions(answeringWith: Self.options(model: "old"))
        let first = Task { await model.loadOptions() }
        try await until(count: 2, of: .options, on: transport)
        await transport.answerOptions(with: Self.options(model: "new"))
        await model.choose(.agent, "codex")
        await model.choose(.agent, "scripted")
        try await transport.releaseHeld()
        await first.value
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(model.options?.models.map(\.id), ["new"])
    }

    func testTypingInThePickerSearchesOnceItPauses() async throws {
        let (model, transport) = try await make(conversation: nil)
        for filter in ["w", "we", "web"] {
            model.folderFilter = filter
            model.folderFilterChanged()
        }
        try await until { model.folders != nil }
        let requests = await transport.requests(of: .folders)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(model.folders?.entries.map(\.name), ["website"])
    }

    func testTheSettingsStartFoldedAndToggle() async throws {
        let (model, _) = try await make()
        XCTAssertFalse(model.isShowingSettings)
        XCTAssertFalse(model.collapseSettings())
        model.toggleSettings()
        XCTAssertTrue(model.isShowingSettings)
        XCTAssertTrue(model.collapseSettings())
        XCTAssertFalse(model.isShowingSettings)
        let (new, _) = try await make(conversation: nil)
        XCTAssertFalse(new.isShowingSettings)
    }

    func testSendingFoldsTheSettingsAndPickingDoesNot() async throws {
        let (model, _) = try await make(conversation: nil)
        model.toggleSettings()
        await model.choose(.model, "script-2")
        XCTAssertTrue(model.isShowingSettings)
        model.draft = "Start"
        await model.send()
        XCTAssertFalse(model.isShowingSettings)
    }

    func testTheSummarySitsAboveTheBoxAndIdleReservesNothing() async throws {
        let (new, _) = try await make(conversation: nil)
        XCTAssertEqual(new.composerRows, [.summary, .box, .project])
        new.toggleSettings()
        XCTAssertEqual(new.composerRows, [.summary, .box, .project], "the pickers open in the summary's row")
        let (working, _) = try await make(upTo: 12)
        XCTAssertEqual(working.composerRows, [.summary, .box])
        working.toggleSettings()
        XCTAssertEqual(working.composerRows, [.summary, .box])
    }

    func testOnlyACutStateLineOpensAndItFoldsAgain() async throws {
        let (model, transport) = try await make(upTo: 12)
        let text = try XCTUnwrap(model.stateLineText)
        XCTAssertFalse(model.canToggleStateLine)
        model.toggleStateLine()
        XCTAssertFalse(model.isStateLineExpanded)

        model.stateLineMeasured(text, isTruncated: true)
        XCTAssertTrue(model.canToggleStateLine)
        model.toggleStateLine()
        XCTAssertTrue(model.isStateLineExpanded)
        XCTAssertEqual(model.composerRows, [.stateLine, .summary, .box])
        model.toggleStateLine()
        XCTAssertFalse(model.isStateLineExpanded)

        model.stateLineMeasured(text, isTruncated: false)
        XCTAssertFalse(model.canToggleStateLine)

        model.stateLineMeasured(text, isTruncated: true)
        model.toggleStateLine()
        try await transport.append(.statusChanged(.init()))
        XCTAssertTrue(model.isStateLineExpanded, "the same kind of state stays open")
        try await transport.append(.stateChanged(.init(kind: .idle)))
        try await until { !model.isStateLineExpanded }
    }

    func testAStartedConversationHasASummaryOfItsOwnChoices() async throws {
        let (model, _) = try await make()
        XCTAssertFalse(model.choicesAreOpen)
        let summary = model.settingsSummary
        XCTAssertTrue(summary.text.hasPrefix(model.agentName))
        XCTAssertTrue(summary.text.hasSuffix(ConversationWording.permissionsName(model.currentPermissions)))
        XCTAssertNil(summary.warning)
    }

    func testAQuestionNeedsAnAnswerBeforeItCanBeSent() async throws {
        let (model, transport) = try await make()
        let prompt = ConversationPrompt(
            prompt: "q1", turn: "t2", kind: .question, title: "Which?",
            options: [.init(id: "a", label: "A"), .init(id: "b", label: "B")], blocking: true)
        XCTAssertFalse(model.canAnswer(prompt))
        model.select("a", in: prompt)
        model.select("b", in: prompt)
        XCTAssertEqual(model.selectedOptions["q1"], ["b"])
        await model.answer(prompt)
        let answers = await transport.requests(of: .answer)
        XCTAssertEqual(answers.count, 1)
    }

    func testBackgroundWorkKeepsTheConversationFromReadingAsIdle() async throws {
        let (model, transport) = try await make()
        let tasks = [ConversationBackgroundTask(id: "b", kind: .command, title: "Run the suite"),
                     ConversationBackgroundTask(id: "a", kind: .agent, title: "")]
        try await transport.append(.stateChanged(.init(kind: .waiting, waitingFor: .message, background: tasks)))
        try await until { !model.state.background.isEmpty }
        XCTAssertEqual(model.stateLineText, "Working · Run the suite, Subagent")
        XCTAssertEqual(ConversationWording.stateDescription(model.state), "Working · 2 in background")
        // It is free to take a message, and only a stop for that work reaches it.
        XCTAssertFalse(model.canInterrupt)
        XCTAssertFalse(model.isWorking)
        await model.interrupt()
        await model.stopBackground()
        let stops = try await transport.requests(of: .interrupt).map {
            try JSONDecoder().decode(ConversationRequest.Interrupt.self, from: $0.payload).background
        }
        XCTAssertEqual(stops, [true])

        try await transport.append(.stateChanged(.init(kind: .working, headline: "Reading", background: tasks)))
        try await until { model.isWorking }
        XCTAssertEqual(model.stateLineText, "Working · Reading")
        XCTAssertFalse(model.canStopBackground)

        try await transport.append(.stateChanged(.init(kind: .waiting, waitingFor: .message)))
        try await until { model.stateLineText == "Idle" }
    }

    // MARK: Steering

    private func queue(_ ids: String..., in transport: ScriptedConversationTransport) async throws {
        let author = ConversationAuthor(clientId: "c", name: "Test Mac", kind: .mac)
        try await transport.append(.stateChanged(.init(kind: .working)))
        for id in ids {
            try await transport.append(.userMessage(.init(message: id, text: id, author: author, delivery: .queued)))
        }
    }

    private func offersSteer(_ id: String, in model: ConversationViewModel) -> Bool {
        message(id, in: model).map { model.offersSteer(from: $0) } ?? false
    }

    func testOnlyTheLastQueuedMessageSteersAndItTakesTheWholeQueue() async throws {
        let (model, transport) = try await make()
        try await queue("q1", in: transport)
        try await until { message("q1", in: model) != nil }
        XCTAssertTrue(offersSteer("q1", in: model))
        try await queue("q2", "q3", in: transport)
        try await until { message("q3", in: model) != nil }
        XCTAssertFalse(offersSteer("q1", in: model))
        XCTAssertFalse(offersSteer("q2", in: model))
        XCTAssertTrue(offersSteer("q3", in: model))

        await model.steerQueue()
        let frames = await transport.requests(of: .steer)
        XCTAssertEqual(frames.count, 1)
        let sent = try JSONDecoder().decode(ConversationRequest.Steer.self, from: XCTUnwrap(frames.first).payload)
        XCTAssertEqual(sent.message, "q3")

        for id in ["q1", "q2", "q3"] { try await transport.append(.messageDelivery(message: id, delivery: .steering)) }
        try await until { message("q3", in: model)?.delivery == .steering }
        XCTAssertFalse(offersSteer("q3", in: model))
        XCTAssertNotNil(ConversationWording.deliveryLabel(.steering))
    }

    func testWhatIsQueuedIsKeptOutOfTheConversationWhileTheAgentWorks() async throws {
        let (model, transport) = try await make()
        try await queue("q1", in: transport)
        try await until { model.messageQueue.map(\.id) == ["q1"] }
        XCTAssertFalse(model.transcript.contains { $0.id == "message:q1" })

        // Between turns nothing has taken it yet, so it does not show in the conversation and leave.
        try await transport.append(.stateChanged(.init(kind: .waiting, waitingFor: .message)))
        try await until { !model.canInterrupt }
        XCTAssertEqual(model.messageQueue.map(\.id), ["q1"])
        try await transport.append(.messageDelivery(message: "q1", delivery: .sending))
        try await until { model.messageQueue.isEmpty }
        XCTAssertEqual(model.transcript.last?.id, "message:q1")
    }

    private func steers(_ transport: ScriptedConversationTransport) async throws -> [Bool?] {
        try await transport.requests(of: .send).map {
            try JSONDecoder().decode(ConversationRequest.Send.self, from: $0.payload).steer
        }
    }

    func testSendingQueuesUnlessAskedToSteer() async throws {
        let (model, transport) = try await make()
        try await queue(in: transport)
        try await until { model.canSteer }
        model.draft = "after"
        await model.send()
        model.draft = "now"
        await model.send(steer: true)
        let sent = try await steers(transport)
        XCTAssertEqual(sent, [nil, true])
    }

    func testAServerThatCannotSteerQueuesInstead() async throws {
        let (model, transport) = try await make()
        await transport.setFeatures([])
        await transport.disconnect()
        try await until { !model.isConnected }
        await transport.reconnect()
        try await until { model.isLive }
        try await queue("q1", in: transport)
        try await until { message("q1", in: model) != nil }
        XCTAssertFalse(model.canSteer)
        XCTAssertFalse(offersSteer("q1", in: model))
        await model.steerQueue()
        model.draft = "now"
        await model.send(steer: true)
        let sent = try await steers(transport)
        XCTAssertEqual(sent, [nil])
        let steerRequests = await transport.requests(of: .steer)
        XCTAssertTrue(steerRequests.isEmpty)
    }

    private func link(in text: NSAttributedString, over words: String) -> URL? {
        let at = (text.string as NSString).range(of: words).location
        return text.attribute(.link, at: at, effectiveRange: nil) as? URL
    }
}
