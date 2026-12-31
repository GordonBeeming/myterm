import Foundation
import XCTest
@testable import MyTermCore

final class ConversationCommandQueryTests: XCTestCase {
    private let catalogue = ScriptedConversationTransport.sampleCatalogue
    private let claude = ConversationCatalogue(agent: .claude, state: .ready, triggers: ["/": .list, "$": .unlisted])
    private let codex = ConversationCatalogue(
        agent: .codex, state: .ready, triggers: ["/": .unlisted, "$": .list], notes: ["/": "Type $ for skills."])

    private func query(_ text: String, caret: Int? = nil,
                       in other: ConversationCatalogue? = nil) -> ConversationCommandQuery? {
        ConversationCommandQuery(text: text, caret: caret ?? text.utf16.count, catalogue: other ?? catalogue)
    }

    func testATriggerAtTheStartOrAfterWhitespaceOpens() throws {
        XCTAssertEqual(try XCTUnwrap(query("/rev")).query, "rev")
        let middle = try XCTUnwrap(query("run\n$pi"))
        XCTAssertEqual(middle.trigger, "$")
        XCTAssertEqual(middle.range, 4..<7)
    }

    func testACaretInsideATokenQueriesUpToItAndReplacesAllOfIt() throws {
        let found = try XCTUnwrap(query("/review now", caret: 4))
        XCTAssertEqual(found.query, "rev")
        XCTAssertEqual(found.range, 0..<7)
        XCTAssertNil(query("/review", caret: 0))
        XCTAssertNil(query("/review ", caret: 8))
        XCTAssertNil(query("/review", caret: 20))
    }

    func testSlashesInsideWordsAndPathsAreNotTriggers() {
        XCTAssertNil(query("https://example.com/rev"))
        XCTAssertNil(query("and/or"))
        XCTAssertNil(query("cat /usr/local"))
        XCTAssertNil(query("cat /usr/local", caret: 8))
    }

    func testOnlyTriggersTheCatalogueListsOrExplainsOpen() throws {
        XCTAssertNil(query("$HOME", in: claude))
        XCTAssertNotNil(query("/re", in: claude))
        let explained = try XCTUnwrap(query("/re", in: codex))
        XCTAssertEqual(explained.note, "Type $ for skills.")
        XCTAssertEqual(explained.matches(in: codex), [])
        XCTAssertNil(try XCTUnwrap(query("$p", in: codex)).note)
    }

    func testOffsetsCountUTF16UnitsAfterAnEmoji() throws {
        let found = try XCTUnwrap(query("\u{1F600} /rev"))
        XCTAssertEqual(found.range, 3..<7)
        let entry = try XCTUnwrap(found.matches(in: catalogue).first)
        let result = found.inserting(entry)
        XCTAssertEqual(result.text, "\u{1F600} /core:review ")
        XCTAssertEqual(result.caret, result.text.utf16.count)
    }

    func testInsertingLeavesOneSpaceAndKeepsWhatFollows() throws {
        let found = try XCTUnwrap(query("/rev 318", caret: 4))
        let result = found.inserting(try XCTUnwrap(found.matches(in: catalogue).first))
        XCTAssertEqual(result.text, "/core:review 318")
        XCTAssertEqual(result.caret, 13)
    }

    func testMatchesRankPrefixWordStartSubstringThenDescriptionWithDisabledLast() throws {
        func entry(_ name: String, _ description: String = "", enabled: Bool = true) -> ConversationCatalogueEntry {
            ConversationCatalogueEntry(name: name, trigger: "/", kind: .skill, description: description,
                                       source: .user, enabled: enabled)
        }
        let list = ConversationCatalogue(agent: .claude, state: .ready, triggers: ["/": .list], entries: [
            entry("aaa", "review things"), entry("preview"), entry("code-review"), entry("core:review"),
            entry("review-ux"), entry("review"), entry("rev-off", enabled: false), entry("other"),
        ])
        let found = try XCTUnwrap(query("/REV", in: list))
        XCTAssertEqual(found.matches(in: list).map(\.name),
                       ["review", "review-ux", "code-review", "core:review", "preview", "aaa", "rev-off"])
        XCTAssertEqual(found.matches(in: list, limit: 2).map(\.name), ["review", "review-ux"])
    }

    func testTheArgumentHintFollowsAKnownFirstToken() {
        let hint = "[target] [--depth auto | quick | deep]"
        XCTAssertEqual(catalogue.argumentHint(for: "/core:review 318"), hint)
        XCTAssertEqual(catalogue.argumentHint(for: "/review "), hint)
        XCTAssertNil(catalogue.argumentHint(for: "/core:rev"))
        XCTAssertNil(catalogue.argumentHint(for: "please /compact"))
        XCTAssertNil(catalogue.argumentHint(for: ""))
    }

    func testUnknownValuesDecodeAndAbsentFieldsDefault() throws {
        let json = #"""
        {"agent":"new","state":"warming","triggers":{"/":"later"},
         "entries":[{"name":"x","trigger":"/","kind":"macro","source":"cloud"}]}
        """#
        let decoded = try JSONDecoder().decode(ConversationCatalogue.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.state, .other("warming"))
        XCTAssertEqual(decoded.triggers["/"], .other("later"))
        XCTAssertEqual(decoded.total, 1)
        XCTAssertEqual(decoded.entries.first?.kind, .other("macro"))
        XCTAssertEqual(decoded.entries.first?.source, .other("cloud"))
        XCTAssertEqual(decoded.entries.first?.enabled, true)
    }

    func testPromptGroupFieldsPreviewsNotesAndFeaturesAreOptionalOnTheWire() throws {
        let decoder = JSONDecoder()
        let hello = try decoder.decode(ConversationHelloReply.self,
                                       from: Data(#"{"id":"1","protocol":1,"agents":[]}"#.utf8))
        XCTAssertEqual(hello.features, [])
        let option = try decoder.decode(ConversationPromptOption.self,
                                        from: Data(#"{"id":"a","label":"A","preview":"x"}"#.utf8))
        XCTAssertEqual(option.preview, "x")
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let decision = ConversationDecision.question(choices: ["a"], notes: ["a": "why"])
        XCTAssertEqual(String(decoding: try encoder.encode(decision), as: UTF8.self),
                       #"{"choices":["a"],"notes":{"a":"why"}}"#)
        XCTAssertEqual(try decoder.decode(ConversationDecision.self, from: try encoder.encode(decision)), decision)
    }

    func testOnlyAPromptMarkedAsMarkdownIsReadAsMarkdown() throws {
        func prompt(_ format: String) throws -> ConversationPrompt {
            try JSONDecoder().decode(ConversationPrompt.self, from: Data("""
            {"prompt":"p","turn":"t","kind":"permission","title":"T","detail":"## A"\(format),"options":[],"blocking":true}
            """.utf8))
        }
        XCTAssertTrue(try prompt(#","detailFormat":"markdown""#).isDetailMarkdown)
        XCTAssertFalse(try prompt("").isDetailMarkdown)
        XCTAssertFalse(try prompt(#","detailFormat":"later""#).isDetailMarkdown)
    }

    func testAPromptGroupIsInIndexOrderAndAnsweredOnlyWhenAllOfItIs() throws {
        func prompt(_ index: Int) -> ConversationEvent {
            .promptRequested(ConversationPrompt(
                prompt: "p\(index)", turn: "t", kind: .question, title: "Q\(index)", options: [],
                blocking: true, group: "g", index: index, count: 3))
        }
        func answered(_ index: Int) -> ConversationEvent {
            .promptResolved(ConversationPromptResolution(prompt: "p\(index)", outcome: .answered))
        }
        var timeline = ConversationTimeline()
        XCTAssertNil(timeline.promptGroup("g"))
        for (offset, event) in [prompt(1), prompt(0), answered(0), answered(1)].enumerated() {
            timeline.apply(event, seq: offset + 1)
        }
        let partial = try XCTUnwrap(timeline.promptGroup("g"))
        XCTAssertEqual(partial.prompts.map(\.id), ["p0", "p1"])
        XCTAssertEqual(partial.count, 3)
        XCTAssertFalse(partial.isAnswered)
        timeline.apply(prompt(2), seq: 5)
        XCTAssertEqual(timeline.promptGroup("g")?.isOpen, true)
        timeline.apply(answered(2), seq: 6)
        XCTAssertEqual(timeline.promptGroup("g")?.isAnswered, true)
        XCTAssertEqual(timeline.promptGroup("g")?.isOpen, false)
    }
}

final class ConversationEntityTests: XCTestCase {
    func testEntitiesAreDecodedInOnePass() {
        XCTAssertEqual("&lt;a&gt; &amp; &quot;b&quot; &apos;c&#39; &#233; &#x1F600;".decodingHTMLEntities,
                       "<a> & \"b\" 'c' \u{E9} \u{1F600}")
        XCTAssertEqual("&amp;lt;".decodingHTMLEntities, "&lt;")
        for text in ["a & b", "&", "&;", "&nbsp;", "&#;", "&#x;", "&#+65;", "&#0;", "&#xD800;", "&lt"] {
            XCTAssertEqual(text.decodingHTMLEntities, text)
        }
        XCTAssertEqual("&&lt;".decodingHTMLEntities, "&<")
    }

    func testEntriesShowAndMatchTheDecodedText() throws {
        let entry = ConversationCatalogueEntry(name: "x", trigger: "/", kind: .command,
                                               description: "Read &quot;this&quot;", argumentHint: "&lt;file&gt;",
                                               source: .user)
        XCTAssertEqual(entry.displayDescription, "Read \"this\"")
        XCTAssertEqual(entry.displayArgumentHint, "<file>")
        XCTAssertEqual(entry.description, "Read &quot;this&quot;")
        let catalogue = ConversationCatalogue(agent: .claude, state: .ready, triggers: ["/": .list],
                                              entries: [entry])
        let query = try XCTUnwrap(ConversationCommandQuery(text: "/\"th", caret: 4, catalogue: catalogue))
        XCTAssertEqual(query.matches(in: catalogue).map(\.name), ["x"])
    }
}

final class ConversationUnifiedTriggerTests: XCTestCase {
    private let codex = ConversationCatalogue(
        agent: .codex, state: .ready, triggers: ["/": .unlisted, "$": .list], notes: ["/": "Type $ for skills."],
        entries: [
            ConversationCatalogueEntry(name: "ping", trigger: "$", kind: .skill, argumentHint: "[word]",
                                       source: .project),
            ConversationCatalogueEntry(name: "core:pr", trigger: "$", kind: .skill, source: .plugin),
            ConversationCatalogueEntry(name: "off", trigger: "$", kind: .skill, source: .user, enabled: false),
        ])

    private func sent(_ text: String) -> String {
        codex.translatingForAgent(text, unifiedTrigger: true)
    }

    func testSlashOffersTheOtherTriggersEntriesAndInsertsSlash() throws {
        let query = try XCTUnwrap(ConversationCommandQuery(
            text: "/pi", caret: 3, catalogue: codex, unifiedTrigger: true))
        XCTAssertNil(query.note)
        XCTAssertEqual(query.trigger, "/")
        XCTAssertEqual(query.matches(in: codex).map(\.invocation), ["/ping"])
        XCTAssertEqual(query.inserting(try XCTUnwrap(query.matches(in: codex).first)).text, "/ping ")

        let off = try XCTUnwrap(ConversationCommandQuery(text: "/pi", caret: 3, catalogue: codex))
        XCTAssertEqual(off.note, "Type $ for skills.")
        XCTAssertEqual(off.matches(in: codex), [])
    }

    func testWholeWordsNamingASkillAreRewritten() {
        XCTAssertEqual(sent("/ping then\n/core:pr 318 --draft"), "$ping then\n$core:pr 318 --draft")
        XCTAssertEqual(sent("\u{1F600} /ping"), "\u{1F600} $ping")
    }

    func testEverythingElseIsLeftAlone() {
        for text in ["/usr/bin", "/unknown", "/pingpong", "/ping.", "/Ping", "/off", "a/ping",
                     "https://example.com/ping", "run `x /ping` now", "``a ` /ping``",
                     "```\n/ping\n```", "~~~sh\n /ping", "```\n``\n/ping"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testCodeEndsWhereItEnds() {
        XCTAssertEqual(sent("```\n/ping\n```\n/ping"), "```\n/ping\n```\n$ping")
        XCTAssertEqual(sent("`a` /ping `b`"), "`a` $ping `b`")
        XCTAssertEqual(sent("a ` alone /ping\n\n`"), "a ` alone $ping\n\n`")
    }

    func testCodeBlocksOfEveryShapeAreLeftAlone() {
        for text in ["    /ping", "\t/ping", "text\n\n    /ping", ">     /ping", "-     /ping",
                     "- item\n\n      /ping", "~~~\n/ping\n~~~", "   ```\n/ping\n   ```",
                     "> ~~~\n> /ping\n> ~~~", "> > ```\n> > /ping", "- ```\n  /ping\n  ```",
                     "1. item\n\n    ~~~\n    /ping\n    ~~~", "````\n```\n/ping\n````",
                     "~~~\n    ~~~\n/ping", "```` a ``` /ping ````"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testALineOutsideCodeIsStillRewritten() {
        XCTAssertEqual(sent("> ~~~\n> x\n> ~~~\n> /ping"), "> ~~~\n> x\n> ~~~\n> $ping")
        XCTAssertEqual(sent("> ```\n> x\n\n/ping"), "> ```\n> x\n\n$ping")
        XCTAssertEqual(sent("- ```\n  x\n  ```\n- /ping"), "- ```\n  x\n  ```\n- $ping")
        XCTAssertEqual(sent("    x\n/ping"), "    x\n$ping")
        XCTAssertEqual(sent("run this\n    /ping"), "run this\n    $ping")
        XCTAssertEqual(sent("- item\n\n    /ping"), "- item\n\n    $ping")
    }

    func testAQuoteInsideAListItemKeepsItsFence() {
        for text in ["- > ~~~\n  > /ping\n  > ~~~", "1. > ```\n   > /ping", "- a\n  - > ~~~\n    > /ping",
                     "> - > ~~~\n>   > /ping", "- > ~~~\n\n  > ~~~\n  > /ping", "- >     /ping"] {
            XCTAssertEqual(sent(text), text)
        }
        XCTAssertEqual(sent("- > ~~~\n  > x\n  > ~~~\n  > /ping"), "- > ~~~\n  > x\n  > ~~~\n  > $ping")
        XCTAssertEqual(sent("- > ~~~\n- /ping"), "- > ~~~\n- $ping")
    }

    func testAHeadingsBackticksPairOnlyWithEachOther() {
        for text in ["`literal\n# `x /ping`", "> `literal\n> ## `x /ping`", "- `literal\n  # `x /ping`"] {
            XCTAssertEqual(sent(text), text)
        }
        XCTAssertEqual(sent("# a `\n/ping `"), "# a `\n$ping `")
        // Neither of these is a heading, so the span runs on across the line break.
        XCTAssertEqual(sent("`a\n#b /ping`"), "`a\n#b /ping`")
    }

    func testAnInlineSpanStopsAtABlankLine() {
        for text in ["`a\n\n`x /ping `",
                     "`a\n  \n`x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAThematicBreak() {
        for text in ["`a\n***\n`x /ping `",
                     "`a\n---\n`x /ping `",
                     "`a\n___\n`x /ping `",
                     "`a\n* * *\n`x /ping `",
                     "`a\n- - -\n`x /ping `",
                     "`a\n    ***\n`x /ping `",
                     "> `a\n> ***\n> `x /ping `",
                     "- `a\n  ***\n  `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAHeading() {
        for text in ["`a\n# h\n`x /ping `",
                     "`a\n    # h\n`x /ping `",
                     "> `a\n> # h\n> `x /ping `",
                     "- `a\n  # h\n  `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAFence() {
        for text in ["`a\n```\n```\n`x /ping `",
                     "`a\n~~~\n~~~\n`x /ping `",
                     "> `a\n> ```\n> ```\n> `x /ping `",
                     "- `a\n  ```\n  ```\n  `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAListItemStarting() {
        for text in ["`a\n- `x /ping `",
                     "`a\n1. `x /ping `",
                     "`a\n    - `x /ping `",
                     "- `a\n- `x /ping `",
                     "> `a\n> - `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAListEnding() {
        for text in ["- `a\n`x /ping `",
                     "1. `a\n`x /ping `",
                     "> - `a\n> `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAQuoteStarting() {
        for text in ["`a\n> `x /ping `",
                     "`a\n    > `x /ping `",
                     "- `a\n  > `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanStopsAtAQuoteEnding() {
        for text in ["> `a\n`x /ping `",
                     "> > `a\n> `x /ping `"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnInlineSpanRunsOnWhereTheRendererKeepsOneBlock() {
        for text in ["`a\n/ping`", "`a\n    /ping`", "`a\n--\n/ping`", "`a\n#\n/ping`", "- `a\n  /ping`",
                     "> `a\n> /ping`"] {
            XCTAssertEqual(sent(text), text)
        }
    }

    func testAnIndentedFenceInAParagraphIsStillAFence() {
        XCTAssertEqual(sent("a\n    ```\n/ping"), "a\n    ```\n/ping")
        XCTAssertEqual(sent("    ```\n/ping"), "    ```\n/ping")
    }

    func testAnEscapedBacktickOpensNothing() {
        XCTAssertEqual(sent(#"\` ` /ping `"#), #"\` ` /ping `"#)
        XCTAssertEqual(sent(#"\`` /ping `"#), #"\`` /ping `"#)
        XCTAssertEqual(sent(#"\` /ping `"#), #"\` $ping `"#)
        // An escaped backslash leaves the backtick after it free to open.
        XCTAssertEqual(sent(#"\\` /ping `"#), #"\\` /ping `"#)
    }

    func testABackslashInsideASpanDoesNotKeepItOpen() {
        XCTAssertEqual(sent(#"` /ping \` /ping"#), #"` /ping \` $ping"#)
    }

    func testModeOffOrAnAgentThatListsSlashChangesNothing() {
        XCTAssertEqual(codex.translatingForAgent("/ping", unifiedTrigger: false), "/ping")
        var claude = codex
        claude.triggers = ["/": .list, "$": .unlisted]
        XCTAssertEqual(claude.translatingForAgent("/ping", unifiedTrigger: true), "/ping")
    }

    func testTheArgumentHintWorksForTheSlashForm() {
        XCTAssertEqual(codex.argumentHint(for: "/ping ", unifiedTrigger: true), "[word]")
        XCTAssertNil(codex.argumentHint(for: "/ping "))
        XCTAssertEqual(codex.argumentHint(for: "$ping ", unifiedTrigger: true), "[word]")
    }
}

@MainActor
final class ConversationCatalogueSessionTests: XCTestCase {
    private func start(features: [String]? = nil, route: [String]? = nil, relayed: Bool = false)
        async throws -> (ConversationSession, ScriptedConversationTransport) {
        let transport = try ScriptedConversationTransport(jsonl: ConversationFixture.data(), isRelayed: relayed)
        if let features { await transport.setFeatures(features) }
        await transport.setRouteFeatures(route)
        let session = ConversationSession(transport: transport, client: .init(name: "Tester", kind: .test))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        for _ in 0..<1000 {
            if case .ready = session.connection { return (session, transport) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ConversationSessionError.timedOut
    }

    func testTheCatalogueIsAskedForByConversationOrByFolder() async throws {
        let (session, transport) = try await start()
        XCTAssertTrue(session.supports(ConversationFeature.catalogue))
        let started = try await session.catalogue(conversation: "conv-1")
        XCTAssertEqual(started, ScriptedConversationTransport.sampleCatalogue)
        _ = try await session.catalogue(agent: .scripted, baseFolder: "/w", project: "demo",
                                        profile: "work", refresh: true)
        let bodies = try await transport.requests(of: .catalogue).map {
            try JSONDecoder().decode(ConversationRequest.Catalogue.self, from: $0.payload)
        }
        XCTAssertEqual(bodies.map(\.conversation), ["conv-1", nil])
        XCTAssertEqual(bodies.map(\.refresh), [nil, true])
        XCTAssertEqual(bodies.last?.project, "demo")
        XCTAssertEqual(bodies.last?.profile, "work")
    }

    func testARelayedClientUsesOnlyWhatTheServerAndTheRouteBothList() async throws {
        let catalogue = ConversationFeature.catalogue
        let groups = ConversationFeature.promptGroups
        let (olderRoute, _) = try await start(relayed: true)
        XCTAssertEqual(olderRoute.serverFeatures, [])
        let (partRoute, _) = try await start(route: [catalogue], relayed: true)
        XCTAssertEqual(partRoute.serverFeatures, [catalogue])
        let (olderHost, _) = try await start(features: [], route: [catalogue, groups], relayed: true)
        XCTAssertEqual(olderHost.serverFeatures, [])
        let (direct, _) = try await start()
        XCTAssertEqual(direct.serverFeatures, [catalogue, ConversationFeature.images, groups, ConversationFeature.steer,
                                               ConversationFeature.stopBackground])
    }

    func testAServerWithoutTheFeatureIsNeverAsked() async throws {
        let (session, transport) = try await start(features: [])
        let catalogue = try await session.catalogue(agent: .claude, baseFolder: "/w")
        XCTAssertEqual(catalogue.state, .unavailable)
        XCTAssertEqual(catalogue.agent, .claude)
        XCTAssertNotNil(catalogue.message)
        let requests = await transport.requests(of: .catalogue)
        XCTAssertTrue(requests.isEmpty)
    }
}
