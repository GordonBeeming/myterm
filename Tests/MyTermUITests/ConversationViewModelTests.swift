@testable import MyTermCore
import XCTest

@testable import MyTermUI

@MainActor
final class ConversationViewModelTests: XCTestCase {
    private var opened: [(URL, Bool)] = []

    private func fixture() throws -> [ConversationSequencedEvent] {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../Fixtures/Conversation/basic-events.jsonl").standardizedFileURL
        let decoder = JSONDecoder()
        return try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map {
            try decoder.decode(ConversationSequencedEvent.self, from: Data($0))
        }
    }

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

    func testStateWordingForEveryState() {
        let cases: [(ConversationState, String)] = [
            (.idle, "Idle"),
            (.init(kind: .working), "Working"),
            (.init(kind: .working, headline: "Run tests"), "Working · Run tests"),
            (.init(kind: .waiting, waitingFor: .permission), "Waiting for you · a permission"),
            (.init(kind: .waiting, waitingFor: .question), "Waiting for you · a question"),
            (.init(kind: .waiting, waitingFor: .review), "Waiting for you · a review"),
            (.init(kind: .waiting, waitingFor: .message), "Idle"),
            (.init(kind: .waiting), "Waiting for you"),
            (.init(kind: .waiting, waitingFor: .other("signature")), "Waiting for you"),
        ]
        for (state, expected) in cases {
            XCTAssertEqual(ConversationWording.stateDescription(state), expected)
        }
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

    func testOnlyABlockedAgentIsShownAsWaitingForThePerson() {
        for waitingFor in [ConversationWaitingFor.permission, .question, .review, .other("signature")] {
            let state = ConversationState(kind: .waiting, waitingFor: waitingFor)
            XCTAssertTrue(state.needsPerson)
            XCTAssertEqual(ConversationWording.shownKind(state), .waiting)
        }
        for state in [ConversationState(kind: .waiting, waitingFor: .message), .idle] {
            XCTAssertFalse(state.needsPerson)
            XCTAssertEqual(ConversationWording.shownKind(state), .idle)
        }
        XCTAssertEqual(ConversationWording.shownKind(.init(kind: .working)), .working)
    }

    private let markdown = "## Title\n\nFirst line\nsecond line\n\n- one\n  - nested\n- two\n\n1. first\n\n```\nlet a = 1\nlet b = 2\n```\n\nSee [docs](https://example.com)."

    func testCopyingAWholeAnswerKeepsMarkersAndNewlines() {
        let text = ConversationAttributedText().answer(ConversationMarkdown.blocks(markdown))
        XCTAssertEqual(ConversationAttributedText.copyText(text, range: NSRange(location: 0, length: text.length)),
                       "Title\nFirst line\nsecond line\n• one\n  • nested\n• two\n1. first\nlet a = 1\nlet b = 2\nSee docs.")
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

    private func link(in text: NSAttributedString, over words: String) -> URL? {
        let at = (text.string as NSString).range(of: words).location
        return text.attribute(.link, at: at, effectiveRange: nil) as? URL
    }

    func testAFileLinkInAnAnswerIsALinkOnlyWhenFilesCanBeOpened() {
        let blocks = ConversationMarkdown.blocks(
            "- [PNG infographic](/tmp/out/info.png)\n- [Summary](file:///tmp/out/a%20b.html)\n- [web](https://example.com)")
        let linked = ConversationAttributedText().answer(blocks)
        XCTAssertEqual(link(in: linked, over: "PNG")?.path, "/tmp/out/info.png")
        XCTAssertEqual(link(in: linked, over: "Summary")?.path, "/tmp/out/a b.html")
        let plain = ConversationAttributedText(linksFiles: false).answer(blocks)
        XCTAssertNil(link(in: plain, over: "PNG"))
        XCTAssertNotNil(link(in: plain, over: "web"))
        #if os(macOS)
        let at = (plain.string as NSString).range(of: "PNG").location
        XCTAssertEqual(plain.attribute(.toolTip, at: at, effectiveRange: nil) as? String, "/tmp/out/info.png")
        #endif
    }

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

    func testCopyingAReplyGivesMarkdownAndItsStructureForRichEditors() throws {
        let copy = ConversationCopy.reply("# T\n\n- a <b>\n\n```\nx < 1\n```")
        XCTAssertEqual(copy.plain, "# T\n\n- a <b>\n\n```\nx < 1\n```")
        XCTAssertEqual(copy.html, "<meta charset=\"utf-8\"><h1>T</h1><ul><li>a &lt;b&gt;</li></ul><pre><code>x &lt; 1</code></pre>")
        let rtf = try XCTUnwrap(copy.rtf)
        XCTAssertTrue(String(decoding: rtf.prefix(6), as: UTF8.self).hasPrefix("{\\rtf"))
        XCTAssertNil(ConversationCopy.message("hello").html)
    }

    private let table = "Before\n\n| Name | Link |\n|---|--:|\n| one | [After](https://example.com) |\n| | `x` |"

    func testATableIsLaidOutInCellsWithWorkingLinks() throws {
        let text = ConversationAttributedText().answer(ConversationMarkdown.blocks(table + "\n\nNext"))
        XCTAssertFalse(text.string.contains("|"))
        XCTAssertEqual(link(in: text, over: "After")?.host(), "example.com")
        let block = try XCTUnwrap((text.attribute(
            .paragraphStyle, at: (text.string as NSString).range(of: "After").location, effectiveRange: nil)
            as? NSParagraphStyle)?.textBlocks.first as? NSTextTableBlock)
        XCTAssertEqual([block.startingRow, block.startingColumn, block.table.numberOfColumns], [1, 1, 2])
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

    func testCopyingATableSeparatesItsCells() {
        for (tail, copied) in [("", ""), ("\n\nNext", "\n\nNext")] {
            let text = ConversationAttributedText().answer(ConversationMarkdown.blocks(table + tail))
            XCTAssertEqual(ConversationAttributedText.copyText(text, range: NSRange(location: 0, length: text.length)),
                           "Before\nName\tLink\none\tAfter\n\tx" + copied)
        }
        let odd = ConversationAttributedText().answer(ConversationMarkdown.blocks("a\u{200B}b"))
        XCTAssertEqual(ConversationAttributedText.copyText(odd, range: NSRange(location: 0, length: odd.length)), "a\u{200B}b")
        let spaced = ConversationAttributedText().answer(ConversationMarkdown.blocks("A|B\n-|-\n**\u{200B}value**|x"))
        XCTAssertEqual(ConversationAttributedText.copyText(spaced, range: NSRange(location: 0, length: spaced.length)),
                       "A\tB\n\u{200B}value\tx")
        XCTAssertEqual(ConversationHTML.body(ConversationMarkdown.blocks("A|B\n-|:-:\n~~1~~|2")),
                       "<table><thead><tr><th>A</th><th style=\"text-align:center\">B</th></tr></thead><tbody>"
                           + "<tr><td><del>1</del></td><td style=\"text-align:center\">2</td></tr></tbody></table>")
    }

    func testACodeBlockCopiesItsCodeOnly() {
        let text = ConversationAttributedText().answer(
            ConversationMarkdown.blocks("Before\n\n```\nlet a = 1\n\nlet b = 2\n```\n\nAfter"))
        let blocks = ConversationTextMeasure.codeBlocks(text, width: 300)
        XCTAssertEqual(blocks.map(\.code), ["let a = 1\n\nlet b = 2"])
        XCTAssertGreaterThan(blocks[0].frame.height, 40)
        XCTAssertGreaterThan(blocks[0].frame.minY, 10)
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

    func testAListRowSaysTheStateItsGlyphShows() {
        var summary = ConversationSummary(id: "c", title: "Fix input", agent: .claude, baseFolder: "/tmp",
                                          folder: "/tmp", updatedAt: "")
        for (state, words) in [(ConversationState(kind: .working), "Working"),
                               (.init(kind: .waiting, waitingFor: .permission), "Waiting for you · a permission"),
                               (.init(kind: .waiting, waitingFor: .message), "Idle")] {
            summary.state = state
            XCTAssertEqual(ConversationListRow.accessibilityLabel(summary), "Fix input, \(words), Claude")
        }
    }

    private func listing(_ summaries: [ConversationSummary]) async throws -> ConversationViewModel {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, list: summaries)
        let model = await model(over: transport)
        try await model.session.list()
        return model
    }

    private func summary(_ id: String, startedIn folder: String?, archived: Bool = false) -> ConversationSummary {
        ConversationSummary(id: id, title: id, agent: .claude, baseFolder: "/tmp/projects",
                            folder: "/tmp/worktrees/\(id)", updatedAt: "", archived: archived, startFolder: folder)
    }

    func testOnlyTheChosenFoldersConversationsAreOffered() async throws {
        let model = try await listing([
            summary("here", startedIn: "/tmp/projects"),
            summary("demo", startedIn: "/tmp/projects/demo"),
            summary("old", startedIn: "/tmp/projects/demo", archived: true),
            summary("elsewhere", startedIn: "/srv/other"),
        ])
        XCTAssertEqual(model.openableConversations.map(\.id), ["here"])
        await pick("/tmp/projects/demo", in: model)
        XCTAssertEqual(model.openableConversations.map(\.id), ["demo"])
        await pick("/tmp/projects/empty", in: model)
        XCTAssertEqual(model.openableConversations, [])
        await pick("/tmp/projects", in: model)
        XCTAssertNil(model.picks.project)
        XCTAssertEqual(model.openableConversations.map(\.id), ["here"])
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

    func testARefusedFirstMessageLeavesTheChoicesOpen() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 })
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", openURL: { _, _ in }, pickFolderElsewhere: { nil })
        await model.activate()
        model.draft = "Start"
        await model.send()
        XCTAssertEqual(model.conversationID, "conv-1")
        XCTAssertTrue(model.choicesAreOpen)
        XCTAssertEqual(model.draft, "Start")
        XCTAssertTrue(model.chips.contains { $0.kind == .agent && $0.isPicker })

        await model.send()
        var creates = await transport.count(.create)
        XCTAssertEqual(creates, 1, "unchanged choices reuse the conversation")

        await model.choose(.model, "script-2")
        await model.send()
        creates = await transport.count(.create)
        let archives = await transport.count(.archive)
        XCTAssertEqual(creates, 2)
        XCTAssertEqual(archives, 0, "another client may have used the first conversation since")
        XCTAssertEqual(model.conversationID, "conv-2")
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

    func testARefreshShowsWhatTheServerNowOffers() async throws {
        let (model, transport) = try await offering([.ask, .plan, .skip])
        XCTAssertFalse(try permissionsChip(model).choices.contains { $0.id == "full" })
        var result = Self.options()
        result.permissions = [.ask, .plan, .skip, .full]
        await transport.answerOptions(with: result)
        await model.refreshOptions()
        XCTAssertEqual(try permissionsChip(model).choices.map(\.id), ["ask", "plan", "skip", "full"])
    }

    func testAPickSurvivesARefresh() async throws {
        let (model, transport) = try await offering([.ask, .plan, .skip])
        await model.choose(.model, "m1")
        await model.choose(.permissions, "plan")
        await transport.answerOptions(with: Self.options(model: "m2"))
        await model.refreshOptions()
        XCTAssertEqual(model.picks.model, "m1")
        XCTAssertEqual(model.currentPermissions, .plan)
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

    func testAnImpossibleContextCountIsClamped() {
        XCTAssertEqual(ConversationStatusStrip.contextPercent(.init(contextUsed: .max, contextWindow: 1)), 100)
        XCTAssertEqual(ConversationStatusStrip.contextPercent(.init(contextUsed: .min, contextWindow: 1)), 0)
    }

    func testAnswerParsedAsItStreamsMatchesTheWholeParse() {
        let text = "```foo`bar\n\nIntro\n\n```\na\n\nb\n```\n\n1. one\n\n2. two\n\n   more\n\n> quote\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n# Head\ntail"
        let cache = ConversationStreamingMarkdown()
        for end in text.indices {
            let partial = String(text[...end])
            XCTAssertEqual(cache.blocks(for: partial), ConversationMarkdown.blocks(partial), partial)
        }
        XCTAssertFalse(cache.settled.isEmpty)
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

    func testTheStatusStripNamesAWorktreeOnlyWhenItAddsSomething() {
        func names(_ worktree: String, folder: String) -> [String] {
            let status = ConversationStatus(repository: "demo", worktree: worktree, branch: "main")
            return ConversationStatusStrip.items(status, origin: nil, folder: folder).map(\.text)
        }
        XCTAssertEqual(names("demo", folder: "/tmp/demo"), ["demo", "main"])
        XCTAssertEqual(names("demo", folder: "/tmp/demo/src"), ["src", "main"])
        XCTAssertEqual(names("fix-input", folder: "/tmp/fix-input"), ["fix-input", "main"])
        XCTAssertEqual(names("fix-input", folder: "/tmp/demo"), ["demo", "fix-input", "main"])
    }

    func testTheStripShowsBothFoldersOnlyWhenTheyDiffer() {
        let status = ConversationStatus(repository: "demo", worktree: "fix-input")
        XCTAssertEqual(ConversationStatusStrip.items(status, origin: "/tmp/demo", folder: "/tmp/fix-input"),
                       [.origin("/tmp/demo"), .folder("/tmp/fix-input", isWorktree: true)])
        XCTAssertEqual(ConversationStatusStrip.items(.init(), origin: "/tmp/demo/", folder: "/tmp/demo"),
                       [.folder("/tmp/demo", isWorktree: false)])
    }

    func testANarrowStripKeepsTheWorkingFolderAndLosesNothing() {
        let status = ConversationStatus(contextUsed: 1, contextWindow: 10, worktree: "w", branch: "b",
                                        model: "m", reasoning: "high")
        let items = ConversationStatusStrip.items(status, origin: "/tmp/demo", folder: "/tmp/w")
        let layouts = ConversationStatusStrip.layouts(items)
        XCTAssertEqual(layouts.first?.omitted, [])
        XCTAssertEqual(layouts[1].omitted, [.origin("/tmp/demo")])
        XCTAssertEqual(layouts.last?.shown, [.folder("/tmp/w", isWorktree: true)])
        for layout in layouts {
            XCTAssertEqual(Set(layout.shown + layout.omitted), Set(items))
        }
    }

    func testTheStripLeavesTheModelToTheSummaryAndSaysWhatEachItemIs() {
        let status = ConversationStatus(contextUsed: 34, contextWindow: 100, worktree: "w", branch: "b",
                                        model: "m", reasoning: "high")
        let items = ConversationStatusStrip.items(status, origin: "/tmp/demo", folder: "/tmp/w")
        XCTAssertEqual(items.map(\.text), ["34%", "demo", "w", "b"])
        XCTAssertEqual(items.map(\.help), [
            "Context used: 34% of the model's window", "Where this conversation started: /tmp/demo",
            "Where the agent is working: /tmp/w", "Branch: b",
        ])
        XCTAssertEqual(ConversationStatusStrip.artifactsHelp, "Artifacts in this conversation")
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

    /// A small tree: a folder's subfolders by path. A path that is not in it cannot be listed.
    private func browsing() async throws -> (ConversationViewModel, RefusingTransport) {
        let tree = [
            "/": ["tmp"], "/tmp": ["projects"], "/tmp/projects": ["demo", "locked"],
            "/tmp/projects/demo": ["src"], "/tmp/projects/demo/src": [String](),
        ]
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, folders: { tree[$0] })
        return (await model(over: transport), transport)
    }

    func testClickingAndReturnBothGoIntoAFolder() async throws {
        let (model, _) = try await browsing()
        await model.showProjectPicker()
        await model.choose(model.pickerRows[0])
        XCTAssertEqual(model.browsedFolder, "/tmp/projects/demo")
        model.folderFilter = "sr"
        await model.chooseHighlighted()
        XCTAssertEqual(model.browsedFolder, "/tmp/projects/demo/src")
        XCTAssertEqual(model.folderFilter, "")
        XCTAssertEqual(model.pickerEmptyText, "No folders inside")
        // Return with nothing to take does nothing, and never closes.
        await model.chooseHighlighted()
        XCTAssertTrue(model.isShowingProjectPicker)
        XCTAssertNil(model.picks.project)
    }

    func testClosingChoosesTheShownFolderAndReopeningStartsThere() async throws {
        let (model, transport) = try await browsing()
        await model.showProjectPicker()
        await model.choose(model.pickerRows[0])
        await model.choose(model.pickerRows[0])
        await model.closeProjectPicker()?.value
        XCTAssertFalse(model.isShowingProjectPicker)
        XCTAssertEqual(model.picks.project, "/tmp/projects/demo/src")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.folder, "/tmp/projects/demo/src")
        XCTAssertEqual(body.baseFolder, "/tmp/projects")
    }

    func testReopeningStartsFromTheChosenFolderAndTheWorkspaceIsNoProject() async throws {
        let (model, _) = try await browsing()
        await pick("/tmp/projects/demo", in: model)
        await model.showProjectPicker()
        XCTAssertEqual(model.browsedFolder, "/tmp/projects/demo")
        await model.browseUp()
        await model.closeProjectPicker()?.value
        XCTAssertNil(model.picks.project)
    }

    func testUpGoesToTheParentAndStopsAtTheRoot() async throws {
        let (model, _) = try await browsing()
        await model.showProjectPicker()
        for parent in ["/tmp", "/"] {
            await model.browseUp()
            XCTAssertEqual(model.browsedFolder, parent)
        }
        XCTAssertFalse(model.canBrowseUp)
        await model.browseUp()
        XCTAssertEqual(model.browsedFolder, "/")
        XCTAssertEqual(model.pickerRows.first?.id, "folder:/tmp")
    }

    func testAFolderThatFailsToListKeepsTheLastGoodOne() async throws {
        let (model, _) = try await browsing()
        await model.showProjectPicker()
        model.folderFilter = "lock"
        await model.chooseHighlighted()
        XCTAssertNotNil(model.foldersError)
        XCTAssertEqual(model.browsedFolder, "/tmp/projects")
        await model.closeProjectPicker()?.value
        XCTAssertNil(model.picks.project)
    }

    private func pick(_ folder: String, in model: ConversationViewModel) async {
        await model.showProjectPicker()
        await model.choose(.folder(path: folder, name: "", isRepository: false, branch: nil))
        await model.closeProjectPicker()?.value
    }

    private func model(over transport: RefusingTransport) async -> ConversationViewModel {
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects", openURL: { _, _ in }, pickFolderElsewhere: { nil })
        await model.activate()
        return model
    }

    private func until(count expected: Int, of kind: ConversationRequestKind,
                       on transport: RefusingTransport) async throws {
        for _ in 0..<400 {
            if await transport.count(kind) == expected { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    func testAFirstMessageThatMayHaveBeenStoredLocksTheChoices() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, sendError: .internalError)
        let model = await model(over: transport)
        model.draft = "Start"
        await model.send()
        XCTAssertFalse(model.choicesAreOpen)
        XCTAssertEqual(model.draft, "", "putting it back would invite sending it twice")
        XCTAssertNotNil(model.actionError)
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

    func testPicksTheNewProjectDoesNotOfferAreDropped() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { project in
            Self.options(profile: project == nil ? "home" : "work", model: project == nil ? "m1" : "m2")
        })
        let model = await model(over: transport)
        await model.choose(.profile, "home")
        await model.choose(.model, "m1")
        await model.choose(.permissions, "skip")
        await pick("/tmp/projects/other", in: model)
        XCTAssertNil(model.picks.profile)
        XCTAssertNil(model.picks.model)
        XCTAssertNil(model.picks.permissions)
        XCTAssertEqual(model.currentModel, "m2")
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

    /// The server offers models m1 and m2, and its own defaults are m1, low, ask.
    private func modelWithDefaults() async throws -> (ConversationViewModel, RefusingTransport) {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { _ in
            ConversationOptionsResult(
                agents: [], profiles: [],
                defaults: .init(agent: .scripted, model: "m1", reasoning: "low", permissions: .ask),
                models: [.init(id: "m1", label: "m1"), .init(id: "m2", label: "m2"), .init(id: "m3", label: "m3")],
                reasonings: ["low", "high"])
        })
        return (await model(over: transport), transport)
    }

    private func assertStarts(_ subject: ConversationViewModel, _ model: String, _ reasoning: String,
                              _ permissions: ConversationPermissions,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(subject.currentModel, model, file: file, line: line)
        XCTAssertEqual(subject.currentReasoning, reasoning, file: file, line: line)
        XCTAssertEqual(subject.currentPermissions, permissions, file: file, line: line)
    }

    func testWithoutSettingsTheAgentsOwnDefaultsStand() async throws {
        let (model, _) = try await modelWithDefaults()
        assertStarts(model, "m1", "low", .ask)
    }

    func testSettingsForTheChosenAgentBeatItsOwnDefaults() async throws {
        let (model, transport) = try await modelWithDefaults()
        model.settingsDefaults = { agent in
            agent == .scripted ? .init(model: "m2", reasoning: "high", permissions: .plan) : .init()
        }
        assertStarts(model, "m2", "high", .plan)
        XCTAssertEqual(model.chips.first { $0.kind == .model }?.value, "m2")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.model, "m2")
        XCTAssertEqual(body.reasoning, "high")
        XCTAssertEqual(body.permissions, .plan)
    }

    func testASettingTheServerDoesNotOfferIsIgnored() async throws {
        let (model, _) = try await modelWithDefaults()
        model.settingsDefaults = { _ in .init(model: "gone", reasoning: "gone", permissions: .plan) }
        assertStarts(model, "m1", "low", .plan)
    }

    func testASetupScriptsDefaultsBeatSettings() async throws {
        let (model, transport) = try await modelWithDefaults()
        model.settingsDefaults = { _ in .init(model: "m2", reasoning: "high", permissions: .skip) }
        model.usesSetupScript = { true }
        assertStarts(model, "m1", "low", .ask)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.model, "m1")
        XCTAssertEqual(body.permissions, .ask)
    }

    func testSettingsFillWhatTheSetupScriptLeavesOpen() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { _ in
            ConversationOptionsResult(agents: [], profiles: [], defaults: .init(agent: .scripted),
                                      models: [], reasonings: [])
        })
        let model = await model(over: transport)
        model.settingsDefaults = { _ in .init(model: "m2", reasoning: "high", permissions: .plan) }
        model.usesSetupScript = { true }
        assertStarts(model, "m2", "high", .plan)
    }

    func testAScriptsWorktreeAnswerBeatsTheSetting() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(worktree: false) })
        let model = await model(over: transport)
        model.usesSetupScript = { true }
        model.settingsDefaults = { _ in .init(worktree: true) }
        XCTAssertTrue(model.offersWorktree)
        XCTAssertFalse(model.usesWorktree)
    }

    func testTheWorktreeSettingAppliesWhenTheScriptIsSilent() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(worktree: nil) })
        let model = await model(over: transport)
        model.usesSetupScript = { true }
        XCTAssertTrue(model.offersWorktree)
        XCTAssertFalse(model.usesWorktree)
        model.settingsDefaults = { _ in .init(worktree: true) }
        XCTAssertTrue(model.usesWorktree)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.worktree, true)
    }

    func testThePersonsWorktreeTickHoldsAcrossProjects() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(worktree: true) })
        let model = await model(over: transport)
        model.usesSetupScript = { true }
        XCTAssertTrue(model.usesWorktree)
        model.setWorktree(false)
        await pick("/tmp/projects/demo", in: model)
        XCTAssertFalse(model.usesWorktree)
    }

    func testAPickBeatsEveryDefault() async throws {
        let (model, transport) = try await modelWithDefaults()
        model.settingsDefaults = { _ in .init(model: "m2", reasoning: "high", permissions: .skip) }
        model.usesSetupScript = { true }
        await model.choose(.model, "m3")
        await model.choose(.reasoning, "high")
        await model.choose(.permissions, "plan")
        assertStarts(model, "m3", "high", .plan)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.model, "m3")
        XCTAssertEqual(body.permissions, .plan)
    }

    /// Claude and Codex each with their own models and, under a setup script, their own answers.
    /// Only Claude offers the "work" profile; both offer "home".
    nonisolated private static func options(for agent: ConversationAgent, scripted: Bool) -> ConversationOptionsResult {
        let isCodex = agent == .codex
        let models = isCodex ? ["x1", "x2", "x3"] : ["c1", "c2", "c3"]
        let profiles = isCodex ? ["home"] : ["home", "work"]
        return ConversationOptionsResult(
            agents: [], profiles: profiles.map { ConversationChoice(id: $0, label: $0) },
            defaults: scripted
                ? .init(agent: agent, model: models[2], reasoning: "low",
                        permissions: isCodex ? .plan : .ask)
                : .init(agent: agent),
            models: models.map { ConversationChoice(id: $0, label: $0) }, reasonings: ["low", "high"],
            permissions: [.ask, .plan, .skip])
    }

    private func switchingAgents(scripted: Bool) async throws -> (ConversationViewModel, RefusingTransport) {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 },
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: scripted) })
        let model = await model(over: transport)
        model.usesSetupScript = { scripted }
        await model.choose(.agent, "codex")
        await model.choose(.agent, "claude")
        return (model, transport)
    }

    func testSwitchingAgentStartsFromThatAgentsSettings() async throws {
        let (model, transport) = try await switchingAgents(scripted: false)
        model.settingsDefaults = { agent in
            agent == .codex ? .init(model: "x2", reasoning: "low", permissions: .skip)
                : .init(model: "c2", reasoning: "high", permissions: .plan)
        }
        await model.choose(.model, "c1")
        await model.choose(.reasoning, "low")
        await model.choose(.permissions, "ask")
        await model.choose(.profile, "home")
        model.setWorktree(true)
        await pick("/tmp/projects/demo", in: model)
        await model.choose(.permissions, "ask")

        await model.choose(.agent, "codex")
        assertStarts(model, "x2", "low", .skip)
        XCTAssertNil(model.picks.permissions)
        XCTAssertEqual(model.picks.profile, "home")
        XCTAssertEqual(model.picks.project, "/tmp/projects/demo")
        XCTAssertEqual(model.picks.worktree, true)

        await model.choose(.permissions, "plan")
        await model.choose(.agent, "claude")
        assertStarts(model, "c2", "high", .plan)
        XCTAssertNil(model.picks.model)

        await model.choose(.agent, "codex")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.model, "x2")
        XCTAssertEqual(body.permissions, .skip)
    }

    func testSwitchingAgentUnderASetupScriptTakesItsAnswersForThatAgent() async throws {
        let (model, _) = try await switchingAgents(scripted: true)
        await model.choose(.model, "c1")
        await model.choose(.permissions, "skip")
        await model.choose(.profile, "work")
        await model.choose(.agent, "codex")
        assertStarts(model, "x3", "low", .plan)
        XCTAssertNil(model.picks.profile)
        await model.choose(.agent, "claude")
        assertStarts(model, "c3", "low", .ask)
    }

    // MARK: What a project remembers

    private final class Memory {
        var sets: [String: ConversationPicks] = [:]
        var used: [(folder: String, picks: ConversationPicks)] = []
    }

    private let myTerm = "/tmp/projects/myterm", pokemon = "/tmp/projects/pokemon", finance = "/tmp/projects/finance"

    /// Claude is the host's agent for a folder nothing was used in, and a setup script makes worktrees.
    private func remembering(
        _ sets: [String: ConversationPicks], over given: RefusingTransport? = nil
    ) async throws -> (ConversationViewModel, Memory, RefusingTransport) {
        let transport = try given ?? RefusingTransport(
            log: fixture().filter { $0.seq <= 1 },
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let memory = Memory()
        memory.sets = sets
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            baseFolder: "/tmp/projects",
            rememberedChoices: { memory.sets[$0] ?? ConversationPicks(agent: .claude) },
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        model.usesSetupScript = { true }
        model.onChoicesUsed = { memory.used.append(($0, $1)) }
        await model.activate()
        return (model, memory, transport)
    }

    func testAChangeStaysAndTheRestFollowsTheProject() async throws {
        let (model, _, _) = try await remembering([
            myTerm: .init(agent: .claude, model: "c2", worktree: true),
            pokemon: .init(agent: .claude, worktree: false),
        ])
        await model.choose(.agent, "codex")
        await pick(myTerm, in: model)
        XCTAssertEqual(model.agent, .codex)
        XCTAssertNil(model.picks.model, "c2 was used with Claude")
        XCTAssertTrue(model.usesWorktree)
        await pick(pokemon, in: model)
        XCTAssertEqual(model.agent, .codex)
        XCTAssertFalse(model.usesWorktree)
    }

    func testEachProjectBringsItsOwnSet() async throws {
        let (model, _, transport) = try await remembering([
            myTerm: .init(agent: .codex, profile: "home", model: "x2", reasoning: "high", permissions: .plan, worktree: true),
            finance: .init(agent: .claude, model: "c3", worktree: false),
        ])
        await pick(myTerm, in: model)
        XCTAssertEqual(model.picks, .init(agent: .codex, profile: "home", model: "x2", reasoning: "high",
                                          permissions: .plan, project: myTerm, worktree: true))
        await pick(finance, in: model)
        XCTAssertEqual(model.picks, .init(agent: .claude, model: "c3", project: finance, worktree: false))
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.agent, .claude)
        XCTAssertEqual(body.model, "c3")
        XCTAssertEqual(body.folder, finance)
        XCTAssertNotEqual(body.worktree, true)
    }

    func testAProjectNeverUsedStartsFromTheHostsDefaults() async throws {
        let (model, _, _) = try await remembering([
            myTerm: .init(agent: .codex, model: "x2", permissions: .skip, worktree: true),
        ])
        await pick(myTerm, in: model)
        await pick(pokemon, in: model)
        XCTAssertEqual(model.picks, .init(agent: .claude, project: pokemon))
    }

    func testAChangedModelKeepsItsAgent() async throws {
        let (model, _, _) = try await remembering([myTerm: .init(agent: .codex, model: "x2", worktree: true)])
        await model.choose(.model, "c1")
        await pick(myTerm, in: model)
        XCTAssertEqual(model.picks, .init(agent: .claude, model: "c1", project: myTerm, worktree: true))
    }

    func testAutoHoldsNothingInAnotherProjectButAProjectsOwnIsRemembered() async throws {
        let (model, _, _) = try await remembering([myTerm: .init(agent: .codex, permissions: .skip)])
        await model.choose(.permissions, "skip")
        await pick(pokemon, in: model)
        XCTAssertNil(model.picks.permissions)
        await pick(myTerm, in: model)
        XCTAssertEqual(model.agent, .codex)
        XCTAssertEqual(model.currentPermissions, .skip)
    }

    func testAProfileTheProjectDoesNotOfferGivesWayToItsOwn() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { project in
            Self.options(profile: project == nil ? "home" : "work")
        })
        let (model, _, _) = try await remembering(
            ["/tmp/projects": .init(agent: .scripted), myTerm: .init(agent: .scripted, profile: "work")], over: transport)
        await model.choose(.profile, "home")
        await pick(myTerm, in: model)
        XCTAssertEqual(model.picks.profile, "work")
    }

    func testAModelTheProjectDoesNotOfferGivesTheAgentBack() async throws {
        let project = myTerm
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, optionsForBoth: { agent, folder in
            var result = Self.options(for: agent ?? .claude, scripted: false)
            if folder == project, agent == .claude {
                result.models.removeAll { $0.id == "c1" }
                result.profiles.removeAll { $0.id == "home" }
            }
            return result
        })
        let (model, _, _) = try await remembering([myTerm: .init(agent: .codex, model: "x2")], over: transport)
        await model.choose(.model, "c1")
        await model.choose(.profile, "home")
        await pick(myTerm, in: model)
        XCTAssertEqual(model.picks, .init(agent: .codex, profile: "home", model: "x2", project: myTerm))
        XCTAssertEqual(model.chips.first { $0.kind == .model }?.choices.map(\.id), ["x1", "x2", "x3"])
        model.draft = "Start"
        XCTAssertTrue(model.canSend)
    }

    func testRememberedFullAccessTheServerWithdrewStartsOnAutoAndSaysSo() async throws {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 }, sendError: .internalError,
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let (model, memory, _) = try await remembering(
            [myTerm: .init(agent: .claude, permissions: .full)], over: transport)
        await pick(myTerm, in: model)
        XCTAssertEqual(model.currentPermissions, .skip)
        XCTAssertNotNil(model.settingsSummary.warning)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.permissions, .skip)
        XCTAssertEqual(memory.used.first?.picks.permissions, .skip, "full access was never given")
    }

    func testWithNothingRememberedAModelDoesNotPickAnAgent() async throws {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 },
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let model = await model(over: transport)
        await model.choose(.model, "c1")
        await pick(myTerm, in: model)
        XCTAssertNil(model.picks.agent)
        let asked = try await transport.lastOptions()
        XCTAssertNil(asked.agent)
    }

    func testARememberedModelNoLongerOfferedStaysGone() async throws {
        let (model, _, _) = try await remembering(["/tmp/projects": .init(agent: .claude, model: "gone")])
        XCTAssertNil(model.picks.model)
        model.setWorktree(true)
        XCTAssertNil(model.picks.model)
    }

    func testGoingStraightBackToAProjectWaitsForItsNewAnswer() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(profile: "home") })
        let (model, _, _) = try await remembering(
            ["/tmp/projects": .init(agent: .scripted, profile: "home"), myTerm: .init(agent: .scripted)], over: transport)
        XCTAssertEqual(model.picks.profile, "home")
        await transport.holdNextOptions(answeringWith: Self.options(profile: "work"))
        await model.showProjectPicker()
        await model.choose(.folder(path: myTerm, name: "", isRepository: false, branch: nil))
        model.closeProjectPicker()
        await model.showProjectPicker()
        await model.choose(.workspace)
        let reload = model.closeProjectPicker()
        model.draft = "Start"
        XCTAssertFalse(model.canSend)
        await reload?.value
        XCTAssertTrue(model.canSend)
        XCTAssertNil(model.picks.profile, "the project has stopped offering it")
    }

    func testSwitchingAgentAwayAndBackFindsTheProjectsSet() async throws {
        let (model, memory, _) = try await remembering([
            "/tmp/projects": .init(agent: .claude, model: "c2", reasoning: "high", worktree: true),
        ])
        await model.choose(.agent, "codex")
        XCTAssertNil(model.picks.model)
        // Another pane starting a conversation here must not move this one.
        memory.sets["/tmp/projects"] = .init(agent: .claude, model: "c3", worktree: false)
        await model.choose(.agent, "claude")
        XCTAssertEqual(model.picks.model, "c2")
        XCTAssertEqual(model.picks.reasoning, "high")
        XCTAssertTrue(model.usesWorktree)
    }

    func testAWorktreeLeftOffIsRememberedAndBeatsALaterDefault() async throws {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 }, sendError: .internalError,
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let (model, memory, _) = try await remembering([:], over: transport)
        model.draft = "Start"
        await model.send()
        XCTAssertEqual(memory.used.first?.picks.worktree, false)

        let (later, _, second) = try await remembering(["/tmp/projects": try XCTUnwrap(memory.used.first?.picks)])
        later.settingsDefaults = { _ in .init(worktree: true) }
        later.draft = "Start"
        await later.send()
        let body = try await second.lastCreate()
        XCTAssertEqual(body.worktree, false)
    }

    func testARetryRemembersWhatTheConversationWasCreatedWith() async throws {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 },
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let (model, memory, _) = try await remembering([:], over: transport)
        model.settingsDefaults = { _ in .init(model: "c1") }
        model.draft = "Start"
        await model.send()
        XCTAssertTrue(memory.used.isEmpty)
        model.settingsDefaults = { _ in .init(model: "c2") }
        await transport.failSends(with: .internalError)
        await model.send()
        let creates = await transport.count(.create)
        XCTAssertEqual(creates, 1)
        XCTAssertEqual(memory.used.first?.picks.model, "c1")
    }

    func testARefusedFirstMessageLeavesNothingToRemember() async throws {
        let (model, memory, _) = try await remembering([:])
        model.draft = "Start"
        await model.send()
        XCTAssertTrue(model.choicesAreOpen)
        XCTAssertTrue(memory.used.isEmpty)
    }

    func testAFirstMessageWithNoClearAnswerIsRememberedOnce() async throws {
        let transport = try RefusingTransport(
            log: fixture().filter { $0.seq <= 1 }, sendError: .internalError,
            optionsForAgent: { Self.options(for: $0 ?? .claude, scripted: false) })
        let (model, memory, _) = try await remembering([:], over: transport)
        await pick(pokemon, in: model)
        await model.choose(.model, "c3")
        model.setWorktree(false)
        model.draft = "Start"
        await model.send()
        model.draft = "More"
        await model.send()
        XCTAssertEqual(memory.used.map(\.folder), [pokemon])
        XCTAssertEqual(memory.used.first?.picks,
                       .init(agent: .claude, model: "c3", project: pokemon, worktree: false))
    }

    private func profileModel(scriptProfile: String?) async throws -> (ConversationViewModel, RefusingTransport) {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { _ in
            ConversationOptionsResult(
                agents: [], profiles: ["home", "work", "side"].map { ConversationChoice(id: $0, label: $0) },
                defaults: .init(agent: .claude, profile: scriptProfile), models: [], reasonings: [])
        })
        let model = await model(over: transport)
        model.usesSetupScript = { true }
        return (model, transport)
    }

    private func profileChip(_ model: ConversationViewModel) -> String? {
        model.chips.first { $0.kind == .profile }?.selected
    }

    func testTheScriptsDefaultProfileBeatsTheSetting() async throws {
        let (model, transport) = try await profileModel(scriptProfile: "home")
        model.settingsDefaults = { _ in .init(profile: "work") }
        XCTAssertEqual(profileChip(model), "home")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.profile, "home")
    }

    func testAProfileSettingAppliesWhenTheScriptGivesNone() async throws {
        let (model, transport) = try await profileModel(scriptProfile: nil)
        model.settingsDefaults = { _ in .init(profile: "work") }
        XCTAssertEqual(profileChip(model), "work")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.profile, "work")
    }

    func testAProfileSettingThatIsNotOfferedIsIgnored() async throws {
        let (model, _) = try await profileModel(scriptProfile: nil)
        model.settingsDefaults = { _ in .init(profile: "gone") }
        XCTAssertNil(profileChip(model))
    }

    func testAPickedProfileHoldsOverTheSettingAndTheScript() async throws {
        let (model, transport) = try await profileModel(scriptProfile: "home")
        model.settingsDefaults = { _ in .init(profile: "work") }
        await model.choose(.profile, "side")
        XCTAssertEqual(profileChip(model), "side")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.profile, "side")
    }

    private func settingsByAgent(_ agent: ConversationAgent) -> ConversationStartingChoices {
        agent == .codex ? .init(model: "x2", permissions: .plan) : .init(profile: "work", model: "c2")
    }

    func testAnOptionsRequestCarriesTheAskedAgentsSettings() async throws {
        let (model, transport) = try await switchingAgents(scripted: true)
        model.settingsDefaults = { self.settingsByAgent($0) }
        await model.refreshOptions()
        var starting = try await transport.lastOptions().starting
        XCTAssertEqual(starting, settingsByAgent(.claude))
        await model.choose(.agent, "codex")
        starting = try await transport.lastOptions().starting
        XCTAssertEqual(starting, settingsByAgent(.codex))
    }

    func testAStartedConversationsOptionsRequestCarriesNoSettings() async throws {
        // A conversation opened by id is started; one whose first send was refused is not.
        let transport = try RefusingTransport(log: fixture(), options: { _ in Self.options() })
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Test Mac", kind: .mac)),
            conversationID: "conv-1", baseFolder: "/tmp/projects", openURL: { _, _ in },
            pickFolderElsewhere: { nil })
        model.settingsDefaults = { self.settingsByAgent($0) }
        await model.activate()
        await model.refreshOptions()
        XCTAssertFalse(model.choicesAreOpen)
        let request = try await transport.lastOptions()
        XCTAssertNil(request.starting)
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

    func testTheSummaryNamesEveryChoiceAndFollowsAPick() async throws {
        let (model, _) = try await offering([.ask, .plan, .skip, .full])
        XCTAssertEqual(model.settingsSummary.text, "\(model.agentName) · auto · m1 · ask")
        await model.choose(.permissions, "full")
        let summary = model.settingsSummary
        XCTAssertEqual(summary.text, "\(model.agentName) · auto · m1 · full access")
        XCTAssertTrue(summary.isFullAccess)
        XCTAssertNil(summary.warning)
        XCTAssertEqual(summary.accessibilityLabel,
                       "Conversation settings: \(model.agentName), profile auto, m1, full access permissions")
    }

    func testAWideRowShowsAllFivePiecesAndANarrowOneDropsTheProfileThenTheAgentsName() {
        let summary = ConversationSettingsSummary(
            agent: "Claude", profile: "work", model: "Opus (1M)", reasoning: "medium", permissions: "full access",
            isFullAccess: true, warning: nil)
        let widths: [ConversationSettingsSummary.Detail: CGFloat] = [.all: 400, .noProfile: 340, .glyphForAgent: 300]
        func pieces(_ available: CGFloat) -> [String] {
            summary.pieces(ConversationSettingsSummary.detail(fitting: available, widths: widths))
        }
        XCTAssertEqual(pieces(1000), ["Claude", "work", "Opus (1M)", "medium", "full access"])
        XCTAssertEqual(pieces(399), ["Claude", "Opus (1M)", "medium", "full access"])
        XCTAssertEqual(pieces(339), ["Opus (1M)", "medium", "full access"])
        XCTAssertEqual(pieces(10), ["Opus (1M)", "medium", "full access"])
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

    func testTheSummaryLeavesOutWhatIsNotThere() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { _ in
            ConversationOptionsResult(
                agents: [], profiles: [], defaults: .init(agent: .claude, model: "m1", reasoning: "medium"),
                models: [ConversationChoice(id: "m1", label: "Opus (1M)")], reasonings: ["medium"])
        })
        let model = await model(over: transport)
        XCTAssertEqual(model.settingsSummary.text, "Claude · Opus (1M) · medium · ask")
        XCTAssertNil(model.settingsSummary.profile)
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

    func testAResolvedModelKeepsTheLabelOfThePickItCameFrom() {
        let models = [ConversationChoice(id: "opus[1m]", label: "Opus (1M)")]
        func label(_ id: String, picked: String?) -> String {
            ConversationViewModel.modelLabel(id, picked: picked, in: models)
        }
        XCTAssertEqual(label("opus[1m]", picked: nil), "Opus (1M)")
        XCTAssertEqual(label("claude-opus-5-6", picked: "opus[1m]"), "Opus (1M)")
        XCTAssertEqual(label("claude-sonnet-5-6", picked: "opus[1m]"), "claude-sonnet-5-6")
        XCTAssertEqual(label("claude-opus-5-6", picked: nil), "claude-opus-5-6")
    }

    func testAStartedConversationHasASummaryOfItsOwnChoices() async throws {
        let (model, _) = try await make()
        XCTAssertFalse(model.choicesAreOpen)
        let summary = model.settingsSummary
        XCTAssertTrue(summary.text.hasPrefix(model.agentName))
        XCTAssertTrue(summary.text.hasSuffix(ConversationWording.permissionsName(model.currentPermissions)))
        XCTAssertNil(summary.warning)
    }

    func testAFullAccessDefaultThatIsNotOfferedIsMarked() async throws {
        let (model, _) = try await offering([.ask, .plan, .skip])
        XCTAssertNil(model.settingsSummary.warning)
        model.settingsDefaults = { _ in .init(permissions: .full) }
        XCTAssertNotNil(model.settingsSummary.warning)
        XCTAssertFalse(model.isShowingSettings)
    }

    func testAPickedProfileThatDisappearsIsMarked() async throws {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 },
                                              options: { _ in Self.options(profile: "home") })
        let model = await model(over: transport)
        await model.choose(.profile, "home")
        await transport.answerOptions(with: Self.options(profile: "work"))
        await model.refreshOptions()
        XCTAssertNotNil(model.settingsSummary.warning)
    }

    private func offering(_ permissions: [ConversationPermissions]?) async throws
        -> (ConversationViewModel, RefusingTransport) {
        let transport = try RefusingTransport(log: fixture().filter { $0.seq <= 1 }, options: { _ in
            var result = Self.options()
            result.permissions = permissions
            return result
        })
        return (await model(over: transport), transport)
    }

    private func permissionsChip(_ model: ConversationViewModel) throws -> ConversationChip {
        try XCTUnwrap(model.chips.first { $0.kind == .permissions })
    }

    func testThePermissionsPickerListsWhatTheServerOffers() async throws {
        let (older, _) = try await offering(nil)
        XCTAssertEqual(try permissionsChip(older).choices.map(\.id), ["ask", "plan", "skip"])
        let (allowed, _) = try await offering([.ask, .full, .skip])
        XCTAssertEqual(try permissionsChip(allowed).choices.map(\.label), ["ask", "auto", "full access"])
    }

    func testPermissionWordingFollowsTheAgent() {
        XCTAssertEqual(ConversationWording.permissionsName(.skip), "auto")
        XCTAssertEqual(ConversationWording.permissionsCaption(.skip, agent: .claude),
                       "Claude decides what needs your approval")
        XCTAssertEqual(ConversationWording.permissionsCaption(.skip, agent: .codex),
                       "No prompts, writes limited to the project")
        XCTAssertEqual(ConversationWording.permissionsCaption(.full, agent: .claude), "No prompts at all")
        XCTAssertEqual(ConversationWording.permissionsCaption(.full, agent: .codex), "No sandbox, no prompts")
        XCTAssertNil(ConversationWording.permissionsCaption(.ask, agent: .claude))
        let note = ConversationSettingsNote(id: 1, change: .init(permissions: .skip, by: ConversationAuthor(clientId: "c1", name: "Mac", kind: ConversationClientKind("mac"))), losesCache: true)
        XCTAssertEqual(ConversationWording.settingsNote(note), "Permissions changed to auto.")
    }

    func testFullAccessIsMarkedAsAWarning() async throws {
        let (model, transport) = try await offering([.ask, .plan, .skip, .full])
        XCTAssertFalse(try permissionsChip(model).isWarning)
        await model.choose(.permissions, "full")
        let chip = try permissionsChip(model)
        XCTAssertTrue(chip.isWarning)
        XCTAssertEqual(chip.accessibilityLabel, "Permissions: full access, No sandbox, no prompts")
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.permissions, .full)
    }

    func testAFullDefaultTheServerDoesNotOfferBecomesSkip() async throws {
        let (model, transport) = try await offering([.ask, .plan, .skip])
        model.settingsDefaults = { _ in .init(permissions: .full) }
        XCTAssertEqual(model.currentPermissions, .skip)
        XCTAssertFalse(try permissionsChip(model).isWarning)
        model.draft = "Start"
        await model.send()
        let body = try await transport.lastCreate()
        XCTAssertEqual(body.permissions, .skip)
    }

    func testAnUnknownPermissionLevelShowsItsName() {
        XCTAssertEqual(ConversationWording.permissionsName(.init("yolo")), "yolo")
    }

    nonisolated private static func options(profile: String = "auto", model: String = "m1",
                                            worktree: Bool? = false) -> ConversationOptionsResult {
        ConversationOptionsResult(
            agents: [], profiles: [ConversationChoice(id: profile, label: profile)],
            defaults: .init(agent: .scripted, profile: profile, model: model, permissions: .ask, worktree: worktree),
            models: [ConversationChoice(id: model, label: model)], reasonings: [])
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

    private func message(_ id: String, in model: ConversationViewModel) -> ConversationMessageEntry? {
        model.entries.lazy.compactMap {
            if case .userMessage(let message) = $0, message.id == id { message } else { nil }
        }.first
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
}

/// A server that turns every message down, gives each create its own conversation, and can
/// answer for the choices itself.
private actor RefusingTransport: ConversationTransport {
    nonisolated let events: AsyncStream<ConversationTransportEvent>
    nonisolated let isRelayed = false
    private nonisolated let continuation: AsyncStream<ConversationTransportEvent>.Continuation
    private let scripted: ScriptedConversationTransport
    private var sendError: ConversationErrorCode
    private let options: (@Sendable (_ project: String?) -> ConversationOptionsResult)?
    private let optionsForAgent: (@Sendable (ConversationAgent?) -> ConversationOptionsResult)?
    private let optionsForBoth: (@Sendable (ConversationAgent?, String?) -> ConversationOptionsResult)?
    private var kinds: [UInt8] = []
    private var created: [Data] = []
    private var asked: [Data] = []
    private var nextOptions: ConversationOptionsResult?
    private var holdsNextOptions = false
    private var held: ConversationFrame?
    private var holdsNextSend = false
    private var holdsNextAnswer = false
    private var answerGate: CheckedContinuation<Void, Never>?
    private var answers: [Data] = []
    private let list: [ConversationSummary]?
    private let folders: (@Sendable (_ path: String) -> [String]?)?

    init(log: [ConversationSequencedEvent], sendError: ConversationErrorCode = .invalid,
         options: (@Sendable (String?) -> ConversationOptionsResult)? = nil, list: [ConversationSummary]? = nil,
         optionsForAgent: (@Sendable (ConversationAgent?) -> ConversationOptionsResult)? = nil,
         optionsForBoth: (@Sendable (ConversationAgent?, String?) -> ConversationOptionsResult)? = nil,
         folders: (@Sendable (String) -> [String]?)? = nil) {
        self.folders = folders
        self.list = list
        self.optionsForAgent = optionsForAgent
        self.optionsForBoth = optionsForBoth
        (events, continuation) = AsyncStream.makeStream(of: ConversationTransportEvent.self)
        scripted = ScriptedConversationTransport(events: log)
        self.sendError = sendError
        self.options = options
        let source = scripted.events
        let continuation = continuation
        Task { for await event in source { continuation.yield(event) } }
    }

    func count(_ kind: ConversationRequestKind) -> Int { kinds.filter { $0 == kind.rawValue }.count }

    func lastCreate() throws -> ConversationRequest.Create {
        try JSONDecoder().decode(ConversationRequest.Create.self, from: created.last ?? Data())
    }

    func lastOptions() throws -> ConversationRequest.Options {
        try JSONDecoder().decode(ConversationRequest.Options.self, from: asked.last ?? Data())
    }

    func answerOptions(with result: ConversationOptionsResult) { nextOptions = result }

    func setCatalogue(_ catalogue: ConversationCatalogue) async { await scripted.setCatalogue(catalogue) }

    /// The next options request gets `result`, but not until it is released.
    func holdNextOptions(answeringWith result: ConversationOptionsResult) {
        nextOptions = result
        holdsNextOptions = true
    }

    func failSends(with code: ConversationErrorCode) { sendError = code }

    /// The next message gets its answer only when released.
    func holdNextSend() { holdsNextSend = true }

    /// The next answer is not carried out until released.
    func holdNextAnswer() { holdsNextAnswer = true }

    var isHoldingAnswer: Bool { answerGate != nil }

    func releaseAnswer() {
        answerGate?.resume()
        answerGate = nil
    }

    func sentAnswers() throws -> [ConversationRequest.Answer] {
        try answers.map { try JSONDecoder().decode(ConversationRequest.Answer.self, from: $0) }
    }

    func append(_ event: ConversationEvent) async throws { try await scripted.append(event) }

    func releaseHeld() throws {
        if let held { continuation.yield(.frame(held)) }
        held = nil
    }

    func send(_ frame: ConversationFrame) async throws {
        struct RequestID: Decodable { let id: String }
        kinds.append(frame.kind)
        let id = try JSONDecoder().decode(RequestID.self, from: frame.payload).id
        switch ConversationRequestKind(rawValue: frame.kind) {
        case .answer:
            answers.append(frame.payload)
            if holdsNextAnswer {
                holdsNextAnswer = false
                await withCheckedContinuation { answerGate = $0 }
            }
            try await scripted.send(frame)
        case .send:
            let reply = try ConversationFrameCodec.frame(
                .error, ConversationErrorReply(id: id, code: sendError, message: "The setup script failed."))
            if holdsNextSend {
                holdsNextSend = false
                held = reply
            } else {
                continuation.yield(.frame(reply))
            }
        case .create:
            created.append(frame.payload)
            let summary = ConversationSummary(
                id: "conv-\(count(.create))", title: "New", agent: .scripted, baseFolder: "/tmp/projects",
                folder: "/tmp/projects", updatedAt: "2026-12-28T00:00:00Z")
            continuation.yield(.frame(try ConversationFrameCodec.frame(
                .ok, ConversationOkReply(id: id, result: ConversationCreateResult(summary: summary)))))
        case .list where list != nil:
            continuation.yield(.frame(try ConversationFrameCodec.frame(
                .ok, ConversationOkReply(id: id, result: ConversationListResult(conversations: list ?? [])))))
        case .folders where folders != nil:
            let asked = try JSONDecoder().decode(ConversationRequest.Folders.self, from: frame.payload)
            guard let names = folders?(asked.path) else {
                continuation.yield(.frame(try ConversationFrameCodec.frame(
                    .error, ConversationErrorReply(id: id, code: .invalid, message: "Could not open the folder."))))
                return
            }
            let entries = names
                .filter { name in asked.filter.map { name.localizedCaseInsensitiveContains($0) } ?? true }
                .map { ConversationFoldersResult.Entry(name: $0, isRepository: false, branch: nil) }
            continuation.yield(.frame(try ConversationFrameCodec.frame(.ok, ConversationOkReply(
                id: id, result: ConversationFoldersResult(path: asked.path, entries: entries, truncated: false)))))
        case .options:
            self.asked.append(frame.payload)
            let asked = try JSONDecoder().decode(ConversationRequest.Options.self, from: frame.payload)
            guard let result = nextOptions ?? optionsForBoth?(asked.agent, asked.project)
                ?? optionsForAgent?(asked.agent) ?? options?(asked.project) else {
                try await scripted.send(frame)
                return
            }
            let reply = try ConversationFrameCodec.frame(.ok, ConversationOkReply(id: id, result: result))
            if holdsNextOptions {
                holdsNextOptions = false
                held = reply
            } else {
                continuation.yield(.frame(reply))
            }
        default:
            try await scripted.send(frame)
        }
    }
}
