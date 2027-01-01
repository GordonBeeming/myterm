import Foundation
@testable import MyTermCore
@testable import MyTermUI
import XCTest

final class ConversationTranscriptRowsTests: XCTestCase {
    private func item(_ id: String) -> ConversationItemRow {
        ConversationItemRow(id: id, kind: .tool, headline: id)
    }

    private var entries: [ConversationEntry] {
        [.error(.init(id: 1, failure: .init(message: "no"))),
         .work(.init(id: "g", turn: "t", isRunning: true, toolCalls: 2, items: [item("a"), item("b")]))]
    }

    private func rows(groups: Set<String> = [], items: Set<String> = [],
                      prompt: ConversationPrompt? = nil) -> [ConversationTranscriptRow] {
        ConversationTranscriptRow.rows(
            entries, time: { _ in Date(timeIntervalSince1970: 5) }, openGroups: groups, openItems: items,
            prompt: { _ in prompt },
            detail: { _ in .init(body: .text("one")) })
    }

    func testAClosedGroupIsOneRow() {
        let rows = rows()
        XCTAssertEqual(rows.map(\.id), ["error:1", "work:g"])
        XCTAssertTrue(rows[1].startsEntry && rows[1].endsEntry)
    }

    func testAnOpenGroupIsARowForEachPartOfOneCard() {
        let rows = rows(groups: ["g"], items: ["a"])
        XCTAssertEqual(rows.map(\.id), [
            "error:1", "work:g", "work:g/item:a", "work:g/item:b",
        ])
        XCTAssertEqual(ConversationTranscriptRow.byEntry(rows).map(\.count), [1, 3])
        XCTAssertEqual(rows.map(\.startsEntry), [true, true, false, false])
        XCTAssertEqual(rows.map(\.endsEntry), [true, false, false, true])
        XCTAssertEqual(rows.map { $0.time != nil }, [true, true, false, false])
        XCTAssertEqual(rows.map(ConversationTimePlace.of), [.own, .over, .none, .none])
    }

    func testAHeadlineIsOneShortLine() {
        XCTAssertEqual(ConversationWording.oneLine("Run tests"), "Run tests")
        XCTAssertEqual(ConversationWording.oneLine("first\r\nsecond"), "first")
        let long = "start " + String(repeating: "é", count: 20_000) + " end\nnext"
        let line = ConversationWording.oneLine(long, limit: 20)
        XCTAssertEqual(line.count, 21)
        XCTAssertTrue(line.hasPrefix("start ") && line.hasSuffix(" end") && line.contains("…"))
    }

    func testShortDetailIsShownWhole() {
        let text = ConversationDetailText("one\ntwo")
        XCTAssertNil(text.more)
        XCTAssertEqual(text.preview, "one\ntwo")
    }

    func testLongDetailIsPreviewed() {
        let lines = (0..<500).map { "line \($0)" }
        let text = ConversationDetailText(lines.joined(separator: "\n"))
        XCTAssertEqual(text.more, "Load all · 488 more lines")
        XCTAssertEqual(text.preview, lines.prefix(12).joined(separator: "\n"))
        XCTAssertEqual(text.full, lines.joined(separator: "\n"))
    }

    func testOneEnormousLineIsBounded() {
        let line = String(repeating: "é", count: 50_000)
        let text = ConversationDetailText(line)
        XCTAssertLessThanOrEqual(text.preview.utf8.count, ConversationDetailText.previewBytes)
        XCTAssertEqual(text.more, "Load all · 48000 more characters")
    }

    func testOnlyAScrollUpByThePersonIsReportedAsASteadyHeight() {
        var report = ConversationScrollReport()
        func say(_ offset: CGFloat, _ height: CGFloat, rows: Int = 10) -> ConversationScrollReport.Position {
            report.report(.init(offset: offset, contentHeight: height), viewportHeight: 100, rows: rows)
        }
        XCTAssertEqual(say(900, 1_000), .init(offset: 900, contentHeight: 1_000))
        // Scrolled up while the estimate of what is above changed.
        XCTAssertEqual(say(700, 950), .init(offset: 700, contentHeight: 1_000))
        XCTAssertEqual(say(690, 1_100), .init(offset: 590, contentHeight: 1_000))
        // An estimate corrected above moves the offset and the height together.
        XCTAssertEqual(say(640, 1_050), .init(offset: 640, contentHeight: 1_050))
        // New rows are never taken for a scroll.
        XCTAssertEqual(say(600, 950, rows: 11), .init(offset: 600, contentHeight: 950))
    }
}
