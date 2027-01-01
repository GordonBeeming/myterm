import Foundation
import XCTest
@testable import MyTermCore

final class ConversationFrameCodecTests: XCTestCase {
    func testRequestFramesCarryKindLengthAndID() throws {
        let frame = try ConversationFrameCodec.frame(
            ConversationRequest.Subscribe(conversation: "c", after: 3), id: "r1")
        XCTAssertEqual(frame.kind, 28)
        let object = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
        XCTAssertEqual(object?["id"] as? String, "r1")
        XCTAssertEqual(object?["after"] as? Int, 3)

        let data = try ConversationFrameCodec.encode(frame)
        XCTAssertEqual(data.prefix(5), Data([28, 0, 0, 0, UInt8(frame.payload.count)]))
    }

    func testOptionsCarryStartingChoicesOnlyWhenThereAreSome() throws {
        func body(_ request: ConversationRequest.Options) throws -> [String: Any] {
            let frame = try ConversationFrameCodec.frame(request, id: "r")
            return try XCTUnwrap(JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
        }
        let plain = try body(.init(baseFolder: "/w"))
        XCTAssertEqual(Set(plain.keys), ["id", "baseFolder"])
        XCTAssertEqual(Set(try body(.init(baseFolder: "/w", starting: .init(), allProfiles: false)).keys),
                       ["id", "baseFolder"])

        let request = ConversationRequest.Options(
            agent: .claude, baseFolder: "/w",
            starting: .init(profile: "work", permissions: .full, worktree: false), allProfiles: true)
        let sent = try body(request)
        XCTAssertEqual(sent["allProfiles"] as? Bool, true)
        let starting = try XCTUnwrap(sent["starting"] as? [String: Any])
        XCTAssertEqual(Set(starting.keys), ["profile", "permissions", "worktree"])
        XCTAssertEqual(starting["permissions"] as? String, "full")
        XCTAssertEqual(starting["worktree"] as? Bool, false)

        let decoded = try JSONDecoder().decode(
            ConversationRequest.Options.self, from: ConversationFrameCodec.frame(request, id: "r").payload)
        XCTAssertEqual(decoded.starting, request.starting)
        XCTAssertTrue(decoded.allProfiles)
    }

    func testDecoderTakesOneByteAtATime() throws {
        let frames = [ConversationFrame(kind: 0xA1, payload: Data("{}".utf8)),
                      ConversationFrame(kind: 0xA3, payload: Data()),
                      ConversationFrame(kind: 0xA2, payload: Data(repeating: 7, count: 300))]
        let bytes = try frames.reduce(into: Data()) { $0.append(try ConversationFrameCodec.encode($1)) }
        var decoder = ConversationFrameDecoder()
        var decoded: [ConversationFrame] = []
        for byte in bytes { decoded += try decoder.append(Data([byte])) }
        XCTAssertEqual(decoded, frames)
    }

    func testOversizedAndMalformedFramesThrow() throws {
        XCTAssertThrowsError(try ConversationFrameCodec.encode(
            ConversationFrame(kind: 1, payload: Data(count: 65_537))))
        XCTAssertThrowsError(try ConversationFrameCodec.frame(
            ConversationRequest.Send(conversation: "c", text: String(repeating: "x", count: 70_000)), id: "r"))

        var decoder = ConversationFrameDecoder()
        XCTAssertThrowsError(try decoder.append(Data([0xA1, 0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertThrowsError(try decoder.append(Data([0xA1, 0, 0, 0, 0])), "the stream stays broken")
    }

    func testSplitPartsJoinInAnyOrder() throws {
        let whole = ConversationFrame(kind: 0xA1, payload: Data((0..<200_000).map { UInt8($0 % 251) }))
        let parts = try ConversationFrameCodec.split(whole, key: "k")
        XCTAssertEqual(parts.count, 5)
        XCTAssertTrue(parts.allSatisfy { $0.payload.count <= ConversationProtocol.maximumPayloadLength })
        var assembler = ConversationPartAssembler()
        var joined: [ConversationFrame] = []
        for part in parts.reversed() { if let frame = try assembler.accept(part) { joined.append(frame) } }
        XCTAssertEqual(joined, [whole])
    }

    func testBadAndOversizedPartsThrow() throws {
        var assembler = ConversationPartAssembler()
        func part(_ key: String, _ index: Int, _ count: Int, _ size: Int) throws -> ConversationFrame {
            try ConversationFrameCodec.frame(.part, ConversationPart(
                key: key, index: index, count: count, kind: 0xA1, chunk: Data(count: size)))
        }
        XCTAssertThrowsError(try assembler.accept(try part("a", 2, 2, 1)))
        XCTAssertThrowsError(try assembler.accept(try part("b", 0, 0, 1)))
        var index = 0
        XCTAssertThrowsError(try {
            while index < 40 {
                _ = try assembler.accept(try part("big", index, 40, 45_000))
                index += 1
            }
        }())
        XCTAssertEqual(index, 23)
        XCTAssertEqual(assembler.pendingKeys, 0)
    }

    func testPartsCannotBeUsedToHoardMemory() throws {
        var assembler = ConversationPartAssembler()
        func part(_ key: String, count: Int, size: Int) throws -> ConversationFrame {
            try ConversationFrameCodec.frame(.part, ConversationPart(
                key: key, index: 0, count: count, kind: 0xA1, chunk: Data(count: size)))
        }
        XCTAssertThrowsError(try assembler.accept(try part("many", count: 65, size: 1)))
        XCTAssertThrowsError(try assembler.accept(try part("empty", count: 2, size: 0)))
        for key in 0..<200 { _ = try assembler.accept(try part("\(key)", count: 2, size: 45_000)) }
        XCTAssertLessThanOrEqual(assembler.pendingLength, 4 * ConversationProtocol.maximumJoinedLength)
    }

    func testAnAbandonedKeyIsDroppedAfterSixtyFourNewerOnes() throws {
        var assembler = ConversationPartAssembler()
        for key in 0...64 {
            _ = try assembler.accept(try ConversationFrameCodec.frame(.part, ConversationPart(
                key: "\(key)", index: 0, count: 2, kind: 0xA1, chunk: Data([1]))))
        }
        XCTAssertEqual(assembler.pendingKeys, 64)
    }
}

final class ConversationMarkdownTests: XCTestCase {
    private func plain(_ text: String) -> [ConversationInline] { [ConversationInline(text)] }

    func testBlocks() {
        let text = """
        # Title
        #### Deep

        A line
        and another.

        - one
          - nested
        - two

        3. three
        4. four

        > quoted
        ---
        ```swift
        let a = 1

        ```
        """
        XCTAssertEqual(ConversationMarkdown.blocks(text), [
            .heading(level: 1, plain("Title")),
            .heading(level: 3, plain("Deep")),
            .paragraph(plain("A line\nand another.")),
            .list(ConversationList(isOrdered: false, items: [
                .init(content: plain("one"),
                      children: ConversationList(isOrdered: false, items: [.init(content: plain("nested"))])),
                .init(content: plain("two")),
            ])),
            .list(ConversationList(isOrdered: true, start: 3, items: [
                .init(content: plain("three")), .init(content: plain("four")),
            ])),
            .quote([.paragraph(plain("quoted"))]),
            .rule,
            .code(language: "swift", text: "let a = 1\n"),
        ])
    }

    private func cells(_ texts: String...) -> [[ConversationInline]] {
        texts.map { $0.isEmpty ? [] : [ConversationInline($0)] }
    }

    func testATableKeepsItsAlignmentLinksAndEveryCell() throws {
        let link = try XCTUnwrap(URL(string: "https://example.com/a"))
        let text = #"""
        Results
        | Name | Count | State | Link |
        |:-----|------:|:---:|---|
        | a \| b | 1 | `x | y` | [After](https://example.com/a) |
        short | row
        | too | many | cells | in | here |
        | one<br>two | | `p \| q` |
        After
        """#
        XCTAssertEqual(ConversationMarkdown.blocks(text), [
            .paragraph(plain("Results")),
            .table(ConversationTable(
                alignments: [.left, .right, .center, .natural], header: cells("Name", "Count", "State", "Link"),
                rows: [
                    cells("a | b", "1") + [[.init("x | y", isCode: true)], [.init("After", link: link)]],
                    cells("short", "row", "", ""),
                    cells("too", "many", "cells", "in | here"),
                    cells("one\ntwo", "") + [[.init("p | q", isCode: true)], []],
                ])),
            .paragraph(plain("After")),
        ])
    }

    func testPipesWithoutADelimiterRowAreNotATable() {
        for text in ["a | b", "a | b\nc | d", "a | b\n---|---|---", "| a |\n| :: |", "a | b\n| --- | -:- |"] {
            XCTAssertEqual(ConversationMarkdown.blocks(text), [.paragraph(plain(text))], text)
        }
        let wide = String(repeating: "|a", count: 51) + "|\n" + String(repeating: "|-", count: 51) + "|"
        XCTAssertEqual(ConversationMarkdown.blocks(wide), [.paragraph(plain(wide))])
        XCTAssertEqual(ConversationMarkdown.blocks("a | b\n---"), [.paragraph(plain("a | b")), .rule])
    }

    func testATableInsideAListOrAQuoteIsStillATable() {
        let table = ConversationMarkdownBlock.table(
            ConversationTable(alignments: [.natural, .natural], header: cells("A", "B"), rows: [cells("1", "2")]))
        XCTAssertEqual(ConversationMarkdown.blocks("1. one\n   | A | B |\n   |---|---|\n   | 1 | 2 |\n2. two"), [
            .list(ConversationList(isOrdered: true, items: [.init(content: plain("one"))])), table,
            .list(ConversationList(isOrdered: true, start: 2, items: [.init(content: plain("two"))])),
        ])
        XCTAssertEqual(ConversationMarkdown.blocks("> A | B\n> ---|---\n> 1 | 2"), [.quote([table])])
    }

    func testTasksStrikethroughAndPictures() throws {
        XCTAssertEqual(ConversationMarkdown.blocks("- [x] done\n- [ ]\tto do\n- [link] x"), [
            .list(ConversationList(isOrdered: false, items: [
                .init(content: plain("done"), isDone: true), .init(content: plain("to do"), isDone: false),
                .init(content: plain("[link] x")),
            ])),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("~~old **bold**~~ ~5 ~~cut"), [
            .init("old ", isStruck: true), .init("bold", isBold: true, isStruck: true), .init(" ~5 ~~cut"),
        ])
        let url = try XCTUnwrap(URL(string: "https://example.com/a.png"))
        XCTAssertEqual(ConversationMarkdown.inlines("![Shot](https://example.com/a.png)![](https://example.com/a.png) wow!"), [
            .init("ShotImage", link: url), .init(" wow!"),
        ])
        let report = try XCTUnwrap(URL(string: "https://example.com/report"))
        XCTAssertEqual(ConversationMarkdown.inlines("[![Preview](https://example.com/a.png)](https://example.com/report)"),
                       [.init("Preview", link: report)])
        XCTAssertEqual(ConversationMarkdown.inlines(#"~~a\~~b~~ **c\"#), [
            .init("a~~b", isStruck: true), .init(#" **c\"#),
        ])
    }

    func testLabelsNestedTooDeepAreShownAsWritten() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        XCTAssertEqual(ConversationMarkdown.inlines("![a ![b ![c](d)](e)](https://example.com)"),
                       [.init("a b ![c](d)", link: url)])
        let depth = 50_000
        for (opener, target) in [("![", "](https://example.com)"), ("[", "](other:x)"), ("![", "](other:x)")] {
            let nested = String(repeating: opener, count: depth) + "x" + String(repeating: target, count: depth)
            let runs = ConversationMarkdown.inlines(nested)
            XCTAssertEqual(runs.count, 1)
            XCTAssertEqual(runs.first?.text.count, nested.count - 2 * (opener.count + target.count))
        }
    }

    func testCutOffCodeFenceRendersAsFarAsItGoes() {
        XCTAssertEqual(ConversationMarkdown.blocks("Before\n```rust\nwrite_all("),
                       [.paragraph(plain("Before")), .code(language: "rust", text: "write_all(")])
        XCTAssertEqual(ConversationMarkdown.blocks("```"), [.code(language: nil, text: "")])
    }

    func testInlineRuns() throws {
        XCTAssertEqual(ConversationMarkdown.inlines("a **b** *c* `d*e` snake_case_name 2 * 3"), [
            .init("a "), .init("b", isBold: true), .init(" "), .init("c", isItalic: true), .init(" "),
            .init("d*e", isCode: true), .init(" snake_case_name 2 * 3"),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("cut **off `here"), plain("cut **off `here"))
    }

    func testAbsolutePathsAndFileURLsLinkToTheFile() {
        func link(_ target: String) -> URL? { ConversationMarkdown.inlines("[f](\(target))").first?.link }
        let file = URL(filePath: "/w/a b.md", directoryHint: .notDirectory)
        XCTAssertEqual(link("</w/a b.md>"), file)
        XCTAssertEqual(link("/w/a%20b.md"), file)
        XCTAssertEqual(link("file:///w/a%20b.md"), file)
        XCTAssertEqual(link("/w/a%20b.md:12"), file)
        XCTAssertEqual(link("/w/a%20b.md#L12"), file)
    }

    func testBareFileReferencesKeepTheirSpellingAndSurroundingPunctuation() {
        let file = URL(filePath: "/tmp/a (1).html", directoryHint: .notDirectory)
        XCTAssertEqual(ConversationMarkdown.inlines("See (file:///tmp/a%20(1).html), /tmp/a%20(1).html:12:3."), [
            .init("See ("), .init("file:///tmp/a%20(1).html", link: file), .init("), "),
            .init("/tmp/a%20(1).html:12:3", link: file), .init("."),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("`/tmp/a (1).html`"), [
            .init("/tmp/a (1).html", isCode: true, link: file),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("`/tmp/a%20b.html` `file:///tmp/a%20b.html`"), [
            .init("/tmp/a%20b.html", isCode: true, link: URL(filePath: "/tmp/a%20b.html")),
            .init(" "),
            .init("file:///tmp/a%20b.html", isCode: true, link: URL(filePath: "/tmp/a b.html")),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("{/tmp/a%20(1).html}"), [
            .init("{"), .init("/tmp/a%20(1).html", link: file), .init("}"),
        ])
        let underscored = URL(filePath: "/tmp/report_", directoryHint: .notDirectory)
        for reference in ["/tmp/report_", "file:///tmp/report_"] {
            XCTAssertEqual(ConversationMarkdown.inlines(reference), [.init(reference, link: underscored)])
        }
        let formatted = ConversationMarkdown.inlines("*a **b /tmp/a%20(1).html***")
        XCTAssertEqual(formatted.filter { $0.link != nil }, [.init("/tmp/a%20(1).html", link: file)])
    }

    func testAnEscapedTablePipeIsPartOfTheFileName() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com"))
        let file = URL(filePath: "/tmp/a|b.md", directoryHint: .notDirectory)
        let blocks = ConversationMarkdown.blocks(#"""
        | Automatic | Explicit |
        | --- | --- |
        | `/tmp/a\|b.md` | [`/tmp/a\|b.md`](https://example.com) |
        | /tmp/a\|b.md | |
        """#)
        XCTAssertEqual(blocks, [.table(ConversationTable(
            alignments: [.natural, .natural], header: cells("Automatic", "Explicit"),
            rows: [[[.init("/tmp/a|b.md", isCode: true, link: file)],
                    [.init("/tmp/a|b.md", isCode: true, link: web)]],
                   [[.init("/tmp/a|b.md", link: file)], []]]))])
    }

    func testBareFileReferencesUseMarkdownEscapes() {
        let file = URL(filePath: "/tmp/my_report.md", directoryHint: .notDirectory)
        for reference in [#"/tmp/my\_report.md"#, #"file:///tmp/my\_report.md"#] {
            let display = reference.replacingOccurrences(of: "\\", with: "")
            XCTAssertEqual(ConversationMarkdown.inlines("See \(reference)."), [
                .init("See "), .init(display, link: file), .init("."),
            ])
        }
        let literalPeriod = URL(filePath: "/tmp/file.", directoryHint: .notDirectory)
        XCTAssertEqual(ConversationMarkdown.inlines(#"/tmp/file\.."#), [
            .init("/tmp/file.", link: literalPeriod), .init("."),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines(#"\"/tmp/my\_report.md\""#), [
            .init("\""), .init("/tmp/my_report.md", link: file), .init("\""),
        ])
        let mixed = URL(filePath: "/tmp/a(1)", directoryHint: .notDirectory)
        XCTAssertEqual(ConversationMarkdown.inlines(#"/tmp/a\(1)"#), [.init("/tmp/a(1)", link: mixed)])
        XCTAssertEqual(ConversationMarkdown.inlines(#"(/tmp/a\).md)"#), [
            .init("("), .init("/tmp/a).md", link: URL(filePath: "/tmp/a).md")), .init(")"),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines(#"(/tmp/a\))"#), [
            .init("("), .init("/tmp/a)", link: URL(filePath: "/tmp/a)")), .init(")"),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines(#"\"/tmp/my\_report.md.\""#), [
            .init("\""), .init("/tmp/my_report.md", link: file), .init(".\""),
        ])
    }

    func testFileReferencesPreserveHashesInFilenames() {
        let file = URL(filePath: "/tmp/report#draft.md")
        for reference in ["`/tmp/report#draft.md`", "/tmp/report#draft.md#L12-L14", "file:///tmp/report%23draft.md"] {
            XCTAssertEqual(ConversationMarkdown.inlines(reference).first?.link, file, reference)
        }
    }

    func testAutomaticLinksRespectCodeAndExplicitDestinations() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com"))
        XCTAssertEqual(ConversationMarkdown.inlines("[`/tmp/a.md`](https://example.com) `https://example.com`"), [
            .init("/tmp/a.md", isCode: true, link: web), .init(" "), .init("https://example.com", isCode: true, link: web),
        ])
        for text in ["file://host/tmp/a.md", "//host/tmp/a.md", "ssh://host/tmp/a.md", "src/tmp/a.md",
                     "/help", "`/review src/a.swift`", "`/model gpt-5.5`", "a/b", "`cat /tmp/a.md`",
                     "`https://example.com and more`"] {
            XCTAssertTrue(ConversationMarkdown.inlines(text).allSatisfy { $0.link == nil }, text)
        }
    }

    func testLinks() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/a_(b)"))
        XCTAssertEqual(ConversationMarkdown.inlines("see (https://example.com/a_(b))."), [
            .init("see ("), .init("https://example.com/a_(b)", link: url), .init(")."),
        ])
        XCTAssertEqual(ConversationMarkdown.inlines("[**docs**](https://example.com/a_(b))"), [
            .init("docs", isBold: true, link: url),
        ])
        for unlinked in ["[run](ssh://host)", "[run](notes/a.md)", "[run](//host/share)", "[run](file://host/a)"] {
            XCTAssertEqual(ConversationMarkdown.inlines(unlinked), plain("run"), unlinked)
        }
    }
}
