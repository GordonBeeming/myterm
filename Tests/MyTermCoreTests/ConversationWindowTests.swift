import Foundation
@testable import MyTermCore
import XCTest

/// A transcript that holds the end of a log shows the end of the whole transcript.
final class ConversationWindowTests: XCTestCase {
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private let author = ConversationAuthor(clientId: "a", name: "Mac", kind: .mac)

    /// A log as a server writes it: turns of work, texts and subagents, with messages sent meanwhile.
    private func log(seed: UInt64, turns: Int) -> [ConversationSequencedEvent] {
        var random = Generator(state: seed)
        var events: [ConversationEvent] = []
        var id = 0
        func next(_ prefix: String) -> String { id += 1; return "\(prefix)\(id)" }
        var queue: [String] = []
        func message(_ delivery: ConversationDelivery) -> String {
            let message = next("m")
            events.append(.userMessage(.init(message: message, text: message, author: author, delivery: delivery)))
            return message
        }
        for _ in 0..<turns {
            for queued in queue { events.append(.messageDelivery(message: queued, delivery: .delivered)) }
            if queue.isEmpty { _ = message(.delivered) }
            queue = []
            let turn = next("t")
            events.append(.stateChanged(.init(kind: .working)))
            events.append(.turnStarted(turn: turn))
            var agents: [String] = []
            for _ in 0..<Int.random(in: 1...25, using: &random) {
                switch Int.random(in: 0..<12, using: &random) {
                case 0, 1:
                    let text = next("i")
                    events.append(.itemStarted(.init(item: text, turn: turn, kind: .text, headline: "")))
                    events.append(.itemCompleted(.init(item: text, status: .ok, headline: "", durationMs: 1, text: text)))
                case 2:
                    let agent = next("i")
                    agents.append(agent)
                    events.append(.itemStarted(.init(item: agent, turn: turn, kind: .tool, headline: agent, tool: "Agent")))
                case 3: queue.append(message(.queued))
                case 4:
                    if let first = queue.first {
                        events.append(.messageDelivery(message: first, delivery: .delivered))
                        queue.removeFirst()
                    }
                case 5:
                    events.append(.artifactAdded(.init(artifact: next("a"), kind: .link, url: "https://example.com")))
                case 6: events.append(.settingsChanged(.init(model: next("model"), by: author)))
                case 7:
                    let prompt = next("p")
                    events.append(.promptRequested(.init(
                        prompt: prompt, turn: turn, kind: .question, title: prompt, options: [], blocking: true)))
                    events.append(.promptResolved(.init(prompt: prompt, outcome: .answered)))
                default:
                    let item = next("i")
                    events.append(.itemStarted(.init(
                        item: item, turn: turn, kind: .tool, headline: item, tool: "Bash",
                        parent: agents.randomElement(using: &random))))
                    events.append(.stateChanged(.init(kind: .working, headline: item)))
                    events.append(.itemCompleted(.init(item: item, status: .ok, headline: item, durationMs: 1)))
                }
            }
            for agent in agents {
                events.append(.itemCompleted(.init(item: agent, status: .ok, headline: agent, durationMs: 1)))
            }
            events.append(.turnCompleted(.init(
                turn: turn, status: Bool.random(using: &random) ? .completed : .interrupted, durationMs: 5, toolCalls: 3)))
            events.append(.stateChanged(.init(kind: .idle)))
        }
        return events.enumerated().map {
            .init(seq: $0.offset + 1, event: $0.element, at: Date(timeIntervalSince1970: Double($0.offset)))
        }
    }

    private func timeline(_ events: [ConversationSequencedEvent]) -> ConversationTimeline {
        var timeline = ConversationTimeline()
        timeline.apply(events)
        return timeline
    }

    private func window(_ log: [ConversationSequencedEvent], last count: Int) -> ConversationTimeline {
        let page = Array(log.suffix(count))
        var timeline = ConversationTimeline()
        timeline.begin(with: page, context: ScriptedConversationTransport.context(of: page, in: log))
        return timeline
    }

    /// A turn whose beginning is not held cannot know its totals.
    private func withoutTotals(_ entries: [ConversationEntry]) -> [ConversationEntry] {
        entries.map { entry in
            guard case .work(var group) = entry else { return entry }
            group.durationMs = nil
            group.turnDurationMs = nil
            group.toolCalls = 0
            return .work(group)
        }
    }

    /// Says where two transcripts part, which a whole printed one does not.
    private func assertSame(_ shown: [ConversationEntry], _ expected: [ConversationEntry], _ place: String,
                            line: UInt = #line) {
        guard shown != expected else { return }
        let index = zip(shown, expected).enumerated().first { $0.element.0 != $0.element.1 }?.offset
        XCTFail("\(place): \(shown.count) against \(expected.count) entries, first different: "
            + (index.map { "\(shown[$0])\nagainst\n\(expected[$0])" } ?? "none"), line: line)
    }

    func testEveryPartIsTheEndOfTheWholeTranscriptAndEarlierPartsCompleteIt() {
        for seed in 0..<10 as Range<UInt64> {
            let log = log(seed: seed, turns: 6)
            let whole = timeline(log)
            for count in stride(from: 1, through: log.count, by: 11) {
                var window = window(log, last: count)
                let place = "seed \(seed), last \(count) of \(log.count)"
                let shown = withoutTotals(window.settledEntries)
                assertSame(shown, withoutTotals(whole.settledEntries.suffix(shown.count)), place)
                XCTAssertEqual(window.waitingMessages, whole.waitingMessages, place)
                XCTAssertEqual(window.artifacts, whole.artifacts, place)
                XCTAssertEqual(window.status, whole.status, place)
                XCTAssertEqual(window.state, whole.state, place)
                XCTAssertEqual(window.lastSequence, whole.lastSequence, place)
                while window.hasEarlier {
                    let end = window.firstSequence - 1
                    let page = Array(log[max(0, end - 60)..<end])
                    window.prepend(page, context: ScriptedConversationTransport.context(of: page, in: Array(log[..<end])))
                }
                assertSame(window.entries, whole.entries, place)
                XCTAssertEqual(window.entries.map(window.time), whole.entries.map(whole.time), place)
                XCTAssertEqual(window.artifacts, whole.artifacts, place)
                if (testRun?.failureCount ?? 0) > 0 { return }
            }
        }
    }

    func testTheMessageThatBeganTheFirstWorkHeldIsThere() {
        let events: [ConversationEvent] = [
            .userMessage(.init(message: "a", text: "a", author: author, delivery: .delivered)), .turnStarted(turn: "t"),
            .turnCompleted(.init(turn: "t", status: .completed, durationMs: 1, toolCalls: 0)),
            .userMessage(.init(message: "b", text: "b", author: author, delivery: .delivered)),
            .stateChanged(.init(kind: .working)), .turnStarted(turn: "u"),
        ]
        let log = events.enumerated().map { ConversationSequencedEvent(seq: $0.offset + 1, event: $0.element) }
        for count in 3...4 {
            XCTAssertEqual(window(log, last: count).entries.map(\.id), ["message:b", "work:u"], "last \(count)")
        }
    }

    func testDetailsStayFreshWhenEarlierPartsComeIn() {
        let log = log(seed: 3, turns: 6)
        var window = window(log, last: 60)
        for item in window.heldItems { window.details[item] = .loaded(.init(item: item), raw: false) }
        XCTAssertFalse(window.details.isEmpty)
        window.prepend(Array(log.prefix(log.count - 60)), context: [])
        XCTAssertTrue(window.staleDetails.isEmpty)
    }

    func testAnAnswerBeingWrittenIsThereHoweverMuchCameSince() throws {
        var events: [ConversationEvent] = [
            .turnStarted(turn: "t"), .itemStarted(.init(item: "answer", turn: "t", kind: .text, headline: "")),
        ]
        for item in 0..<20 {
            events.append(.itemStarted(.init(item: "\(item)", turn: "t", kind: .tool, headline: "", tool: "Bash")))
            events.append(.itemCompleted(.init(item: "\(item)", status: .ok, headline: "", durationMs: 1)))
        }
        let log = events.enumerated().map { ConversationSequencedEvent(seq: $0.offset + 1, event: $0.element) }
        var window = window(log, last: 10)
        window.apply(.itemDelta(item: "answer", offset: 0, text: "So far"), seq: nil)
        // The work after it began earlier than what is held, so that isn't shown in part.
        guard window.entries.count == 1, case .answer(let answer) = window.entries[0] else {
            return XCTFail("\(window.entries)")
        }
        XCTAssertEqual(answer.text, "So far")
        window.prepend(Array(log.prefix(log.count - 10)), context: [])
        XCTAssertEqual(window.entries.count, 2)
    }

    func testAnOpenQuestionComesWithTheAnsweredOnesOfItsGroup() {
        func ask(_ id: String, _ index: Int) -> ConversationEvent {
            .promptRequested(.init(prompt: id, turn: "t", kind: .question, title: id, options: [], blocking: true,
                                   group: "g", index: index, count: 2))
        }
        let events: [ConversationEvent] = [
            .turnStarted(turn: "t"), ask("first", 0), .promptResolved(.init(prompt: "first", outcome: .answered)),
            .stateChanged(.init(kind: .working)), .turnStarted(turn: "u"), ask("second", 1),
        ]
        let log = events.enumerated().map { ConversationSequencedEvent(seq: $0.offset + 1, event: $0.element) }
        for count in 1...log.count {
            let group = window(log, last: count).promptGroup("g")
            XCTAssertEqual(group?.prompts.map(\.id), ["first", "second"], "last \(count)")
            XCTAssertEqual(group?.prompts.first?.isOpen, false)
        }
    }

    func testEventsGoOnFromAPart() {
        for seed in 100..<130 as Range<UInt64> {
            let log = log(seed: seed, turns: 6)
            let whole = timeline(log)
            let split = log.count / 2
            var window = window(Array(log[..<split]), last: 30)
            window.apply(Array(log[split...]))
            let shown = withoutTotals(window.settledEntries)
            assertSame(shown, withoutTotals(whole.settledEntries.suffix(shown.count)), "seed \(seed)")
            XCTAssertGreaterThan(shown.count, 5)
            let end = window.firstSequence - 1
            window.prepend(Array(log[..<end]), context: [])
            assertSame(window.entries, whole.entries, "seed \(seed)")
            if (testRun?.failureCount ?? 0) > 0 { return }
        }
    }

    func testAnOpenQuestionFromBeforeThePartIsShown() {
        var events: [ConversationEvent] = [.turnStarted(turn: "t")]
        for (index, prompt) in ["a", "b"].enumerated() {
            events.append(.promptRequested(.init(
                prompt: prompt, turn: "t", kind: .question, title: prompt, options: [], blocking: true,
                group: "g", index: index, count: 2)))
        }
        events.append(.promptResolved(.init(prompt: "a", outcome: .answered)))
        events.append(.turnStarted(turn: "u"))
        let log = events.enumerated().map { ConversationSequencedEvent(seq: $0.offset + 1, event: $0.element) }
        let window = window(log, last: 1)
        XCTAssertEqual(window.promptGroup("g")?.prompts.map(\.isOpen), [false, true])
    }

    func testAnEarlierPartLeavesWhatWasOnlyToldLive() {
        let log = (1...4).map { ConversationSequencedEvent(seq: $0, event: .turnStarted(turn: "t\($0)")) }
        var window = window(log, last: 1)
        window.apply(.itemStarted(.init(item: "x", turn: "t4", kind: .text, headline: "")), seq: 5)
        window.apply(.itemDelta(item: "x", offset: 0, text: "half a sen"), seq: nil)
        window.apply(.stateChanged(.init(kind: .waiting)), seq: nil)
        window.addLocalMessage(id: "r", text: "hello")
        window.prepend(Array(log[..<3]), context: [])
        XCTAssertFalse(window.hasEarlier)
        XCTAssertEqual(window.state.kind, .waiting)
        XCTAssertTrue(window.entries.contains(.answer(.init(
            id: "x", turn: "t4", text: "half a sen", isStreaming: true, isTruncated: false))))
        XCTAssertTrue(window.isSending)
        window.apply(.itemDelta(item: "x", offset: 10, text: "tence"), seq: nil)
        XCTAssertTrue(window.isStreaming)
    }

    func testAPageThatDoesNotJoinOnChangesNothing() {
        let log = log(seed: 1, turns: 3)
        var window = window(log, last: 10)
        let entries = window.entries
        window.prepend(Array(log[..<5]), context: [])
        XCTAssertEqual(window.entries, entries)
        XCTAssertEqual(window.firstSequence, log.count - 9)
    }
}
