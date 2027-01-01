import XCTest
@testable import MyTermCore
@testable import MyTermUI

@MainActor
final class ConversationCommandMenuTests: XCTestCase {
    private func fixture() throws -> [ConversationSequencedEvent] {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../Fixtures/Conversation/basic-events.jsonl").standardizedFileURL
        let decoder = JSONDecoder()
        return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(ConversationSequencedEvent.self, from: Data($0))
        }
    }

    private func make() async throws -> (ConversationViewModel, ScriptedConversationTransport) {
        let transport = ScriptedConversationTransport(events: try fixture())
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            conversationID: "conv-1", baseFolder: "/tmp/projects", openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        model.catalogueBackoff = .milliseconds(5)
        await model.activate()
        try await until { model.isLive }
        return (model, transport)
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out", file: file, line: line)
    }

    /// Types into the composer and does what the view does when the list is wanted.
    private func type(_ text: String, into model: ConversationViewModel) async {
        model.draft = text
        if model.wantedCatalogue != nil { await model.loadCatalogue() }
    }

    private func names(_ model: ConversationViewModel) -> [String] {
        if case .entries(let entries) = model.suggestions { entries.map(\.invocation) } else { [] }
    }

    func testATriggerOpensTheMenuAndTypingFiltersIt() async throws {
        let (model, transport) = try await make()
        XCTAssertNil(model.suggestions)
        await type("/", into: model)
        XCTAssertEqual(names(model), ["/compact", "/core:review", "/old-notes"])
        await type("/rev", into: model)
        XCTAssertEqual(names(model), ["/core:review"])
        await type("/zzz", into: model)
        XCTAssertEqual(model.suggestions, .noMatch("/zzz"))
        let requests = await transport.requests(of: .catalogue)
        XCTAssertEqual(requests.count, 1)
    }

    func testInsertingReplacesOnlyTheTokenAndLeavesTheCaretAfterOneSpace() async throws {
        let (model, _) = try await make()
        model.draft = "please /co now"
        model.caret = 10
        await model.loadCatalogue()
        model.moveSelection(1)
        XCTAssertEqual(model.selectedSuggestion?.name, "core:review")
        XCTAssertTrue(model.insertSelected())
        XCTAssertEqual(model.draft, "please /core:review now")
        XCTAssertEqual(model.caret, "please /core:review ".utf16.count)
        XCTAssertEqual(model.caretRequest?.offset, model.caret)
        XCTAssertNil(model.suggestions)
    }

    func testTheArgumentHintShowsOnceACommandIsFollowedByASpace() async throws {
        let (model, _) = try await make()
        await type("/compact", into: model)
        XCTAssertNil(model.argumentHint)
        await type("/compact ", into: model)
        XCTAssertEqual(model.argumentHint?.hint, "[instructions]")
    }

    func testEscapeKeepsTheTextAndANewTriggerOpensAgain() async throws {
        let (model, _) = try await make()
        await type("/co", into: model)
        model.dismissMenu()
        XCTAssertNil(model.suggestions)
        XCTAssertEqual(model.draft, "/co")
        model.draft = "/com"
        XCTAssertNil(model.suggestions)
        model.draft = "/com /c"
        XCTAssertFalse(names(model).isEmpty)
    }

    func testADisabledEntryIsNotInserted() async throws {
        let (model, _) = try await make()
        await type("/old", into: model)
        XCTAssertEqual(model.selectedSuggestion?.enabled, false)
        // Left to Return to send and Tab to move on.
        XCTAssertFalse(model.insertSelected())
        XCTAssertEqual(model.draft, "/old")
    }

    func testADollarOpensNothingOnClaude() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(ConversationCatalogue(
            agent: .claude, state: .ready, triggers: ["/": .list, "$": .unlisted]))
        await type("costs about $", into: model)
        await model.loadCatalogue()
        XCTAssertNil(model.suggestions)
    }

    func testASlashThatListsNothingShowsItsNote() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(ConversationCatalogue(
            agent: .codex, state: .ready, triggers: ["/": .unlisted, "$": .list],
            notes: ["/": "Type $ for its skills."]))
        await type("/", into: model)
        XCTAssertEqual(model.suggestions, .note("Type $ for its skills."))
    }

    func testALoadingListIsAskedForAgainUntilItIsReady() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(ConversationCatalogue(agent: .scripted, state: .loading))
        model.catalogueBackoff = .milliseconds(100)
        model.draft = "/"
        let loading = Task { await model.loadCatalogue() }
        try await until { model.currentCatalogue?.state == .loading }
        XCTAssertEqual(model.suggestions, .loading)
        await transport.setCatalogue(ScriptedConversationTransport.sampleCatalogue)
        await loading.value
        XCTAssertFalse(names(model).isEmpty)
    }

    func testAListThatStaysLoadingGivesUpAfterFiveTries() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(ConversationCatalogue(agent: .scripted, state: .loading))
        model.catalogueBackoff = .milliseconds(1)
        await type("/", into: model)
        guard case .unavailable = model.suggestions else { return XCTFail("still waiting") }
        let requests = await transport.requests(of: .catalogue)
        XCTAssertEqual(requests.count, 5)
    }

    func testAnUnavailableListCanBeRetriedAndTypingStillSends() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(ConversationCatalogue(
            agent: .scripted, state: .unavailable, message: "No list."))
        await type("/mine", into: model)
        XCTAssertEqual(model.suggestions, .unavailable("No list."))
        XCTAssertFalse(model.insertSelected())
        XCTAssertTrue(model.canSend)
        await transport.setCatalogue(ScriptedConversationTransport.sampleCatalogue)
        await model.loadCatalogue(refresh: true)
        XCTAssertEqual(model.suggestions, .noMatch("/mine"))
        await model.send()
        XCTAssertTrue(model.draft.isEmpty)
    }

    func testTheBrowserFiltersAndCounts() async throws {
        let (model, _) = try await make()
        model.openCatalogueBrowser()
        XCTAssertTrue(model.isShowingCatalogueBrowser)
        await model.loadCatalogue()
        XCTAssertEqual(model.catalogueCount(kind: nil), 4)
        XCTAssertEqual(model.catalogueCount(kind: .command), 2)
        XCTAssertEqual(model.catalogueCount(kind: .skill), 2)
        XCTAssertEqual(model.catalogueSources.first { $0.source == .plugin("core") }?.count, 1)
        model.catalogueKind = .command
        XCTAssertEqual(model.browserEntries.map(\.name), ["compact", "old-notes"])
        model.catalogueSource = .builtin
        XCTAssertEqual(model.browserEntries.map(\.name), ["compact"])
        model.catalogueKind = nil
        model.catalogueSource = nil
        model.catalogueSearch = "review"
        XCTAssertEqual(model.browserEntries.map(\.name), ["core:review"])
        model.insertBrowserSelection()
        XCTAssertEqual(model.draft, "/core:review ")
        XCTAssertFalse(model.isShowingCatalogueBrowser)
    }

    private func faceted() async throws -> ConversationViewModel {
        let (model, transport) = try await make()
        func entry(_ name: String, _ kind: ConversationCatalogueEntryKind, _ source: ConversationCatalogueSource,
                   plugin: String? = nil, description: String = "") -> ConversationCatalogueEntry {
            ConversationCatalogueEntry(name: name, trigger: "/", kind: kind, description: description,
                                       source: source, plugin: plugin)
        }
        await transport.setCatalogue(ConversationCatalogue(
            agent: .scripted, state: .ready, triggers: ["/": .list],
            entries: [
                entry("compact", .command, .builtin),
                entry("work", .command, .plugin, plugin: "core"),
                entry("worka", .skill, .plugin, plugin: "core"),
                entry("workf", .skill, .project, description: "`/workf &lt;source&gt;`"),
                entry("notes", .skill, .user),
            ]))
        model.openCatalogueBrowser()
        await model.loadCatalogue()
        return model
    }

    private func sources(_ model: ConversationViewModel) -> [ConversationSourceFilter: Int] {
        Dictionary(uniqueKeysWithValues: model.catalogueSources.map { ($0.source, $0.count) })
    }

    func testTheFilterCountsFollowTheSearch() async throws {
        let model = try await faceted()
        model.catalogueSearch = "work"
        XCTAssertEqual(model.catalogueCount(kind: nil), 3)
        XCTAssertEqual(model.catalogueCount(kind: .command), 1)
        XCTAssertEqual(model.catalogueCount(kind: .skill), 2)
        XCTAssertEqual(sources(model), [.project: 1, .plugin("core"): 2])
        XCTAssertEqual(model.catalogueFooter, "3 of 5")

        // Each facet ignores only its own selection.
        model.catalogueKind = .skill
        XCTAssertEqual(sources(model), [.project: 1, .plugin("core"): 1])
        XCTAssertEqual(model.catalogueCount(kind: .command), 1)
        model.catalogueSource = .project
        XCTAssertEqual(model.catalogueCount(kind: nil), 1)
        XCTAssertEqual(model.catalogueCount(kind: .command), 0)
        XCTAssertEqual(sources(model), [.project: 1, .plugin("core"): 1])
        XCTAssertEqual(model.catalogueFooter, "1 of 5")
    }

    func testTheChosenSourceStaysAtNoneAndAnEmptySearchStillCrossesTheFacets() async throws {
        let model = try await faceted()
        model.catalogueSource = .user
        model.catalogueSearch = "work"
        XCTAssertEqual(sources(model), [.user: 0, .project: 1, .plugin("core"): 2])
        model.catalogueSearch = "  "
        XCTAssertEqual(model.catalogueCount(kind: nil), 1)
        XCTAssertEqual(model.catalogueCount(kind: .command), 0)
        XCTAssertEqual(model.catalogueCount(kind: .skill), 1)
        // Without a search a source with none of the chosen kind still shows.
        model.catalogueSource = nil
        model.catalogueKind = .command
        XCTAssertEqual(sources(model), [.builtin: 1, .project: 0, .user: 0, .plugin("core"): 1])
        model.catalogueKind = nil
        XCTAssertEqual(sources(model), [.builtin: 1, .project: 1, .user: 1, .plugin("core"): 2])
        XCTAssertEqual(model.catalogueCount(kind: nil), 5)
        XCTAssertEqual(model.catalogueFooter, "5 loaded")
    }

    func testTheSearchReadsDescriptionsAsTheyAreShown() async throws {
        let model = try await faceted()
        model.catalogueSearch = "<source>"
        XCTAssertEqual(model.browserEntries.map(\.name), ["workf"])
    }

    // MARK: One trigger for every agent

    private func codexCatalogue() -> ConversationCatalogue {
        ConversationCatalogue(
            agent: .codex, state: .ready, triggers: ["/": .unlisted, "$": .list],
            notes: ["/": "Type $ for its skills."],
            entries: [ConversationCatalogueEntry(name: "ping", trigger: "$", kind: .skill, source: .project)])
    }

    private func sentText(_ transport: ScriptedConversationTransport) async throws -> String? {
        let frame = await transport.requests(of: .send).last
        return try frame.map { try JSONDecoder().decode(ConversationRequest.Send.self, from: $0.payload).text }
    }

    func testOneTriggerListsCodexSkillsAndSendsItsOwn() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(codexCatalogue())
        model.unifiedSkillTrigger = true
        await type("/", into: model)
        XCTAssertEqual(names(model), ["/ping"])
        let entry = try XCTUnwrap(model.selectedSuggestion)
        XCTAssertEqual(model.shownInvocation(entry), "/ping")
        XCTAssertEqual(model.sentAs(entry)?.hasSuffix("as $ping"), true)
        model.insertSelected()
        XCTAssertEqual(model.draft, "/ping ")
        await model.send()
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "$ping ")
    }

    func testWithoutOneTriggerTheTextGoesAsTyped() async throws {
        let (model, transport) = try await make()
        await transport.setCatalogue(codexCatalogue())
        await type("/ping", into: model)
        XCTAssertEqual(model.suggestions, .note("Type $ for its skills."))
        await model.send()
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "/ping")
    }

    func testOneTriggerLeavesAClaudeListAlone() async throws {
        let (model, transport) = try await make()
        model.unifiedSkillTrigger = true
        await type("/com", into: model)
        model.insertSelected()
        XCTAssertEqual(model.draft, "/compact ")
        await model.send()
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "/compact ")
    }

    private func holding(_ model: ConversationViewModel, _ transport: ScriptedConversationTransport,
                         backoff: Duration = .milliseconds(100)) async throws -> Task<Void, Never> {
        await transport.setCatalogue(ConversationCatalogue(agent: .codex, state: .loading))
        model.catalogueBackoff = backoff
        model.unifiedSkillTrigger = true
        model.draft = "/ping"
        let sending = Task { await model.send() }
        try await until { model.heldMessage == "/ping" }
        return sending
    }

    func testAMessageIsHeldUntilAListThatArrivesLate() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport)
        var sent = try await sentText(transport)
        XCTAssertNil(sent)
        await transport.setCatalogue(codexCatalogue())
        await sending.value
        sent = try await sentText(transport)
        XCTAssertEqual(sent, "$ping")
        XCTAssertNil(model.heldMessage)
    }

    func testAHeldMessageCanBeSentAsTyped() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport)
        model.sendAsTyped()
        await sending.value
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "/ping")
    }

    func testWithNoListToBeHadTheTextGoesAsTyped() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport)
        await transport.setCatalogue(ConversationCatalogue(agent: .codex, state: .unavailable))
        await sending.value
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "/ping")
    }

    func testAListThatNeverArrivesHoldsTheMessageUntilThePersonDecides() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport, backoff: .milliseconds(1))
        try await until { model.heldProblem != nil }
        XCTAssertEqual(model.heldMessage, "/ping")
        var sent = try await sentText(transport)
        XCTAssertNil(sent)
        model.sendAsTyped()
        await sending.value
        sent = try await sentText(transport)
        XCTAssertEqual(sent, "/ping")
    }

    func testShuttingDownPutsAHeldMessageBackAndEndsTheSend() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport)
        model.shutDown()
        await sending.value
        XCTAssertEqual(model.draft, "/ping")
        XCTAssertNil(model.heldMessage)
        XCTAssertFalse(model.isSending)
        let sent = try await sentText(transport)
        XCTAssertNil(sent)
    }

    func testShuttingDownAfterAReleaseStillKeepsTheMessage() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport)
        model.sendAsTyped()
        model.shutDown()
        await sending.value
        XCTAssertEqual(model.draft, "/ping")
        XCTAssertFalse(model.isSending)
        let sent = try await sentText(transport)
        XCTAssertNil(sent)
    }

    func testARetryThatGetsTheListSendsTheHeldMessage() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport, backoff: .milliseconds(1))
        try await until { model.heldProblem != nil }
        await transport.setCatalogue(codexCatalogue())
        await model.loadCatalogue(refresh: true)
        await sending.value
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "$ping")
        XCTAssertNil(model.heldMessage)
    }

    func testAnInsertAfterEditingWithoutACursorGoesAtTheEnd() async throws {
        let (model, _) = try await make()
        model.openCatalogueBrowser()
        await model.loadCatalogue()
        model.catalogueSearch = "compact"
        model.insertBrowserSelection()
        model.draft += "hello "
        model.forgetCaret()
        model.openCatalogueBrowser()
        model.catalogueSearch = "review"
        model.insertBrowserSelection()
        XCTAssertEqual(model.draft, "/compact hello /core:review ")
    }

    func testTheBrowsersArrowsStartFromTheFirstAndWrap() async throws {
        let (model, _) = try await make()
        model.openCatalogueBrowser()
        await model.loadCatalogue()
        let ids = model.browserEntries.map(\.id)
        XCTAssertNil(model.browserSelection)
        model.moveBrowserSelection(1)
        XCTAssertEqual(model.browserSelection, ids[1])
        model.browserSelection = "gone"
        model.moveBrowserSelection(-1)
        XCTAssertEqual(model.browserSelection, ids.last)
    }

    func testCancellingTheSendNeverSendsWhatWasTyped() async throws {
        let (model, transport) = try await make()
        let sending = try await holding(model, transport, backoff: .milliseconds(1))
        sending.cancel()
        try await until { model.heldProblem != nil }
        let sent = try await sentText(transport)
        XCTAssertNil(sent)
        model.takeBackHeld()
        await sending.value
        XCTAssertEqual(model.draft, "/ping")
        XCTAssertNil(model.heldMessage)
    }

    func testTheChoicesCannotChangeUnderAHeldFirstMessage() async throws {
        let transport = ScriptedConversationTransport(events: try fixture())
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", openURL: { _, _ in }, pickFolderElsewhere: { nil })
        await model.activate()
        let agent = model.agent
        let sending = try await holding(model, transport)
        await model.choose(.agent, "claude")
        XCTAssertEqual(model.agent, agent)
        await transport.setCatalogue(codexCatalogue())
        await sending.value
        let frame = await transport.requests(of: .create).last
        let created = try JSONDecoder().decode(
            ConversationRequest.Create.self, from: try XCTUnwrap(frame).payload)
        XCTAssertEqual(created.agent, agent)
        let sent = try await sentText(transport)
        XCTAssertEqual(sent, "$ping")
    }

    func testADraftsListIsAskedForUnderItsProfile() async throws {
        let transport = ScriptedConversationTransport(events: try fixture())
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", picks: ConversationPicks(profile: "work"), openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        await model.activate()
        await type("/", into: model)
        let frame = await transport.requests(of: .catalogue).last
        let request = try JSONDecoder().decode(
            ConversationRequest.Catalogue.self, from: try XCTUnwrap(frame).payload)
        XCTAssertEqual(request.profile, model.currentProfile)
    }

    // MARK: Questions asked together

    private func question(_ id: String, index: Int) -> ConversationEvent {
        .promptRequested(ConversationPrompt(
            prompt: id, turn: "t2", kind: .question, title: "Question \(id)",
            options: [.init(id: "a", label: "A", preview: "a preview"), .init(id: "b", label: "B")],
            blocking: true, group: "g", index: index, count: 2))
    }

    private func askTwo() async throws
        -> (ConversationViewModel, ScriptedConversationTransport, ConversationPromptGroup) {
        let (model, transport) = try await make()
        try await transport.append(question("g1", index: 0))
        try await transport.append(question("g2", index: 1))
        try await until { model.timeline?.promptGroup("g")?.prompts.count == 2 }
        let group = try XCTUnwrap(model.timeline?.promptGroup("g"))
        return (model, transport, group)
    }

    func testAGroupSendsEveryAnswerWithItsNotesOnlyOnSubmit() async throws {
        let (model, transport, group) = try await askTwo()
        let first = group.prompts[0].request
        let second = group.prompts[1].request
        model.select("a", in: first)
        model.promptNotes["g1"] = ["a": " only here ", "b": "not chosen"]
        XCTAssertEqual(model.previewedOption(of: first)?.preview, "a preview")
        XCTAssertFalse(model.canSubmit(group))
        XCTAssertEqual(model.questionStep(in: group), 0, "updating a draft does not navigate")
        model.promptText["g1"] = "typing"
        XCTAssertEqual(model.questionStep(in: group), 0)
        model.promptText["g1"] = nil
        model.showQuestion(0, in: group)
        XCTAssertEqual(model.questionStep(in: group), 0)
        model.select("b", in: second)
        var answers = await transport.requests(of: .answer)
        XCTAssertTrue(answers.isEmpty)
        XCTAssertTrue(model.canSubmit(group))
        await model.submit(group)
        answers = await transport.requests(of: .answer)
        let sent = try answers.map { try JSONDecoder().decode(ConversationRequest.Answer.self, from: $0.payload) }
        XCTAssertEqual(sent.map(\.prompt), ["g1", "g2"])
        XCTAssertEqual(sent.first?.decision, .question(choices: ["a"], text: nil, notes: ["a": "only here"]))
        XCTAssertEqual(sent.last?.decision, .question(choices: ["b"], text: nil, notes: nil))
    }

    func testSingleChoiceAdvancesToReviewAndEditsStayLocalUntilSubmit() async throws {
        let (model, transport, group) = try await askTwo()
        let first = group.prompts[0].request
        let second = group.prompts[1].request
        let quickChoice = try XCTUnwrap(first.options.first { $0.id == "b" })

        model.selectAndAdvance(quickChoice, in: first) { model.advanceQuestion(from: 0, in: group) }
        XCTAssertEqual(model.questionStep(in: group), 1)
        model.select("b", in: second)
        model.promptNotes[second.prompt] = ["b": "A note for the previous choice"]
        model.setQuestionText("  A different answer  ", in: second)
        XCTAssertNil(model.selectedOptions[second.prompt])
        model.advanceQuestion(from: 1, in: group)
        XCTAssertEqual(model.questionStep(in: group), group.count)
        XCTAssertEqual(model.draftAnswerLines(for: first), ["B"])
        XCTAssertEqual(model.draftAnswerLines(for: second), ["A different answer"])

        model.showQuestion(0, in: group)
        let previewChoice = try XCTUnwrap(first.options.first { $0.id == "a" })
        model.selectAndAdvance(previewChoice, in: first) { model.advanceQuestion(from: 0, in: group) }
        XCTAssertEqual(model.questionStep(in: group), 0)
        model.selectForNote(quickChoice, in: first)
        XCTAssertEqual(model.questionStep(in: group), 0)
        model.promptNotes[first.prompt] = ["b": "Please keep this"]
        model.advanceQuestion(from: 0, in: group)
        XCTAssertEqual(model.questionStep(in: group), group.count)
        XCTAssertEqual(model.draftAnswerLines(for: first), ["B", "Note — Please keep this"])
        let beforeSubmit = await transport.requests(of: .answer)
        XCTAssertTrue(beforeSubmit.isEmpty)

        await model.submit(group)
        let answers = await transport.requests(of: .answer)
        let sent = try answers.map { try JSONDecoder().decode(ConversationRequest.Answer.self, from: $0.payload) }
        XCTAssertEqual(sent.map(\.decision), [
            .question(choices: ["b"], text: nil, notes: ["b": "Please keep this"]),
            .question(choices: [], text: "A different answer", notes: nil),
        ])
    }

    func testSelectingAnOptionReplacesATypedAnswer() async throws {
        let (model, _, group) = try await askTwo()
        let prompt = group.prompts[0].request
        model.setQuestionText("A typed answer", in: prompt)

        model.select("b", in: prompt)

        XCTAssertNil(model.promptText[prompt.prompt])
        XCTAssertEqual(model.draftAnswerLines(for: prompt), ["B"])
        XCTAssertEqual(model.questionDecision(prompt), .question(choices: ["b"], text: nil, notes: nil))
    }

    func testATooLongNoteStopsTheWholeGroup() async throws {
        let (model, transport, group) = try await askTwo()
        model.select("a", in: group.prompts[0].request)
        model.select("a", in: group.prompts[1].request)
        model.promptNotes["g2"] = ["a": String(repeating: "é", count: 1001)]
        XCTAssertNotNil(model.noteProblem("a", of: group.prompts[1].request))
        model.showQuestion(0, in: group)
        await model.submit(group)
        let answers = await transport.requests(of: .answer)
        XCTAssertTrue(answers.isEmpty)
        XCTAssertEqual(model.questionStep(in: group), 1)
    }

    func testNotesAreNotSentToAServerThatWouldDropThem() async throws {
        let transport = ScriptedConversationTransport(events: try fixture())
        await transport.setFeatures([ConversationFeature.catalogue])
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            conversationID: "conv-1", baseFolder: "/tmp/projects", openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        await model.activate()
        try await until { model.isLive }
        XCTAssertFalse(model.canSendNotes)
        let prompt = ConversationPrompt(
            prompt: "q", turn: "t2", kind: .question, title: "Which?",
            options: [.init(id: "a", label: "A")], blocking: true)
        model.select("a", in: prompt)
        model.promptNotes["q"] = ["a": "dropped"]
        await model.answer(prompt)
        let frame = await transport.requests(of: .answer).last
        let sent = try JSONDecoder().decode(
            ConversationRequest.Answer.self, from: try XCTUnwrap(frame).payload)
        XCTAssertEqual(sent.decision, .question(choices: ["a"], text: nil, notes: nil))
    }

    func testAGroupAnsweredElsewhereCloses() async throws {
        let (model, transport, _) = try await askTwo()
        let other = ConversationAuthor(clientId: "c2", name: "Phone", kind: .iphone)
        for id in ["g1", "g2"] {
            try await transport.append(.promptResolved(.init(prompt: id, outcome: .answered, by: other)))
        }
        try await until { model.timeline?.promptGroup("g")?.isOpen == false }
        let group = try XCTUnwrap(model.timeline?.promptGroup("g"))
        XCTAssertFalse(model.canSubmit(group))
    }
}
