import Foundation
import MyTermCore
@testable import MyTermUI
import XCTest

final class ConversationTimesTests: XCTestCase {
    private func event(_ seq: Int, _ body: String, at: Int? = nil) throws -> ConversationSequencedEvent {
        let time = at.map { #","at":\#($0)"# } ?? ""
        return try JSONDecoder().decode(ConversationSequencedEvent.self, from: Data(
            #"{"seq":\#(seq),"event":{\#(body)\#(time)}}"#.utf8))
    }

    private func message(_ id: String) -> String {
        #""type":"message.user","message":"\#(id)","text":"hi","author":{"clientId":"c","name":"Mac","kind":"mac"},"delivery":"delivered""#
    }

    func testEachEntryHasTheTimeOfWhatLastCameThroughForIt() throws {
        var timeline = ConversationTimeline()
        timeline.apply([
            try event(1, message("m"), at: 1_000),
            try event(2, #""type":"turn.started","turn":"t""#, at: 2_000),
            try event(3, #""type":"item.started","item":"i","turn":"t","kind":"tool","headline":"Runs""#, at: 3_000),
            try event(4, #""type":"item.completed","item":"i","status":"ok","headline":"Ran""#, at: 9_000),
            try event(5, #""type":"item.started","item":"a","turn":"t","kind":"text","headline":"""#, at: 10_000),
            try event(6, #""type":"item.completed","item":"a","status":"ok","headline":"","text":"Done""#, at: 12_500),
        ])
        let times = Dictionary(uniqueKeysWithValues: timeline.entries.map { ($0.id, timeline.time(of: $0)) })
        XCTAssertEqual(times, [
            "message:m": Date(timeIntervalSince1970: 1),
            "work:t": Date(timeIntervalSince1970: 9),
            "answer:a": Date(timeIntervalSince1970: 12.5),
        ])
    }

    func testReasoningHasItsOwnLabelAndTurnTimeAppearsOnce() {
        var timeline = ConversationTimeline()
        timeline.apply(.itemStarted(.init(item: "r", turn: "t", kind: .thinking, headline: "Thinking")), seq: 1)
        timeline.apply(.itemCompleted(.init(item: "r", status: .ok, headline: "Thought")), seq: 2)
        timeline.apply(.itemStarted(.init(item: "a", turn: "t", kind: .text, headline: "Update")), seq: 3)
        timeline.apply(.itemStarted(.init(item: "b", turn: "t", kind: .tool, headline: "Test")), seq: 4)
        timeline.apply(.turnCompleted(.init(turn: "t", status: .completed, durationMs: 5000)), seq: 5)
        guard case .work(let first) = timeline.entries.first,
              case .work(let last) = timeline.entries.last else { return XCTFail() }
        XCTAssertEqual(ConversationWording.workSummary(first), "Thought")
        XCTAssertEqual(ConversationWording.workSummary(last), "Worked · 1 tool call · 5s total")
    }

    func testAnEventWithoutATimeOrWithAnUnreadableOneIsStillShown() throws {
        var timeline = ConversationTimeline()
        timeline.apply([try event(1, message("old")), try event(2, message("odd") + #","at":"soon""#)])
        XCTAssertEqual(timeline.entries.count, 2)
        XCTAssertTrue(timeline.entries.allSatisfy { timeline.time(of: $0) == nil })
    }

    func testATimeSurvivesBeingPassedOn() throws {
        for body in [message("m"), #""type":"from.later","x":1"#] {
            let sent = try event(1, body, at: 1_234)
            XCTAssertEqual(sent.at, Date(timeIntervalSince1970: 1.234))
            XCTAssertEqual(try JSONDecoder().decode(ConversationSequencedEvent.self, from: JSONEncoder().encode(sent)), sent)
            let push = ConversationEventPush(conversation: "c", seq: 1, event: sent.event, at: sent.at)
            XCTAssertEqual(try JSONDecoder().decode(ConversationEventPush.self, from: JSONEncoder().encode(push)).at, sent.at)
        }
    }

    func testAnotherDayHasItsDate() {
        let now = Date.now
        XCTAssertEqual(ConversationTimes.lines(now, now: now).count, 1)
        XCTAssertEqual(ConversationTimes.lines(now.addingTimeInterval(-3 * 86_400), now: now).count, 2)
    }

    #if os(macOS)
    private typealias Gesture = ConversationSidewaysScroll.Gesture

    func testOneScrollSidewaysDecidesOnceAndTheNextCanUndoIt() {
        var gesture = Gesture()
        XCTAssertNil(gesture.moved(.init(width: 20, height: 1), begins: true, at: 1))
        XCTAssertEqual(gesture.moved(.init(width: 20, height: 1), begins: false, at: 1.1), true)
        XCTAssertNil(gesture.moved(.init(width: -90, height: 0), begins: false, at: 1.2), "the same scroll")
        XCTAssertEqual(gesture.moved(.init(width: -40, height: 0), begins: true, at: 1.25), false)
        XCTAssertEqual(gesture.moved(.init(width: 40, height: 0), begins: false, at: 3), true, "a wheel after a pause")
    }

    func testReadingUpAndDownNeverDecides() {
        var gesture = Gesture()
        for step in 0..<50 {
            XCTAssertNil(gesture.moved(.init(width: 3, height: 12), begins: step == 0, at: Double(step) / 60))
        }
    }
    #endif
}
