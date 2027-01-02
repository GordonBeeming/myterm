import Foundation
import XCTest
@testable import MyTermCore

/// A long conversation is opened at its newest part, and the rest comes and goes as it is read.
@MainActor
final class ConversationEarlierPartsOfflineTests: XCTestCase {
    private func log(_ count: Int) -> [ConversationSequencedEvent] {
        let author = ConversationAuthor(clientId: "a", name: "Mac", kind: .mac)
        return (1...count).map { seq in
            let (turn, step) = ((seq - 2) / 12, (seq - 2) % 12)
            let item = "\(turn)-\(step / 2)"
            let event: ConversationEvent = switch step {
            case _ where seq == 1:
                .created(.init(id: "c", title: "Long", agent: .scripted, model: "m", baseFolder: "/tmp",
                               folder: "/tmp", updatedAt: "2027-01-01T00:00:00Z"))
            case 0: .userMessage(.init(message: "m\(turn)", text: "\(turn)", author: author, delivery: .delivered))
            case 1: .turnStarted(turn: "\(turn)")
            case 10: .failure(.init(message: "boom"))
            case 11: .turnCompleted(.init(turn: "\(turn)", status: .completed, durationMs: 1, toolCalls: 4))
            case _ where step.isMultiple(of: 2):
                .itemStarted(.init(item: item, turn: "\(turn)", kind: .tool, headline: "Run", tool: "Bash"))
            default: .itemCompleted(.init(item: item, status: .ok, headline: "Run", durationMs: 1))
            }
            return .init(seq: seq, event: event)
        }
    }

    private func wholeCount(_ count: Int) -> Int {
        var whole = ConversationTimeline()
        whole.apply(log(count))
        return whole.entries.count
    }

    private func open(_ count: Int, sendsLatest: Bool = true, trimDelay: Duration = .milliseconds(20))
        async throws -> (ConversationSession, ScriptedConversationTransport) {
        let transport = ScriptedConversationTransport(events: log(count))
        await transport.setSendsLatest(sendsLatest)
        let session = ConversationSession(
            transport: transport, client: .init(name: "Tester", kind: .test), trimDelay: trimDelay)
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        session.open("c")
        return (session, transport)
    }

    private func wait(line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out", line: line)
        throw ConversationSessionError.timedOut
    }

    private func isLive(_ session: ConversationSession) -> Bool { session.liveConversations.contains("c") }

    private func subscribes(_ transport: ScriptedConversationTransport) async throws
        -> [ConversationRequest.Subscribe] {
        try await transport.requests(of: .subscribe).map {
            try JSONDecoder().decode(ConversationRequest.Subscribe.self, from: $0.payload)
        }
    }

    private func loadAll(_ session: ConversationSession) async {
        while session.timeline(for: "c").hasEarlier, session.earlierProblems["c"] == nil {
            await session.loadEarlier("c")
        }
    }

    func testAnOlderServersWholeLogShowsAtOnce() async throws {
        let (session, transport) = try await open(3000, sendsLatest: false)
        let whole = wholeCount(3000)
        try await wait {
            let held = session.timeline(for: "c").entries.count
            XCTAssertTrue(held == 0 || held == whole, "\(held) shown while loading")
            return isLive(session)
        }
        XCTAssertEqual(session.timeline(for: "c").entries.count, whole)
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
        let count = try await subscribes(transport).count
        XCTAssertEqual(count, 12)
    }

    func testAfterAShortBreakOnlyWhatWasMissedIsSentAndAfterALongOneTheNewestPart() async throws {
        let (session, transport) = try await open(3000)
        try await wait { isLive(session) }
        for (missed, requests) in [(10, [3000: nil as Int?]), (2000, [3010: nil, 3266: 1024])] {
            let before = try await subscribes(transport).count
            await transport.disconnect()
            try await wait { !isLive(session) }
            for _ in 0..<missed { try await transport.append(.failure(.init(message: "boom"))) }
            await transport.reconnect()
            try await wait { isLive(session) }
            let asked = try await subscribes(transport).dropFirst(before)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: asked.map { ($0.after, $0.latest) }), requests)
        }
        XCTAssertEqual(session.timeline(for: "c").lastSequence, 5010)
        XCTAssertEqual(session.timeline(for: "c").firstSequence, 5010 - 1023)
    }

    func testSomeoneReadingFurtherUpKeepsTheirPlaceAfterALongBreak() async throws {
        let (session, transport) = try await open(3000)
        try await wait { isLive(session) }
        session.setReading(true, earlierPartOf: "c", reader: UUID())
        let first = session.timeline(for: "c").firstSequence
        await transport.disconnect()
        try await wait { !isLive(session) }
        for _ in 0..<2000 { try await transport.append(.failure(.init(message: "boom"))) }
        await transport.reconnect()
        try await wait { isLive(session) }
        XCTAssertEqual(session.timeline(for: "c").firstSequence, first)
        XCTAssertEqual(session.timeline(for: "c").lastSequence, 5000)
    }

    func testAnEarlierPartThatFailsToLoadSaysSoAndCanBeTriedAgain() async throws {
        let (session, transport) = try await open(3000)
        try await wait { isLive(session) }
        let first = session.timeline(for: "c").firstSequence
        await transport.answerWithError(to: .history, code: .internalError)
        await session.loadEarlier("c")
        XCTAssertNotNil(session.earlierProblems["c"])
        XCTAssertEqual(session.timeline(for: "c").firstSequence, first)
        XCTAssertTrue(session.loadingEarlier.isEmpty)
        await session.loadEarlier("c")
        XCTAssertNil(session.earlierProblems["c"])
        await loadAll(session)
        XCTAssertEqual(session.timeline(for: "c").entries.count, wholeCount(3000))
    }

    func testEarlierPartsAreLetGoOnceNobodyReadsThem() async throws {
        let (session, transport) = try await open(5000)
        try await wait { isLive(session) }
        let (left, right) = (UUID(), UUID())
        session.setReading(true, earlierPartOf: "c", reader: left)
        session.setReading(true, earlierPartOf: "c", reader: right)
        await loadAll(session)
        session.setReading(false, earlierPartOf: "c", reader: left)
        try await transport.append(.failure(.init(message: "boom")))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(session.timeline(for: "c").hasEarlier, "the other pane still reads them")
        session.setReading(false, earlierPartOf: "c", reader: right)
        try await wait { session.timeline(for: "c").hasEarlier }
        XCTAssertEqual(session.timeline(for: "c").firstSequence, 5001 - 1023)
        try await wait { isLive(session) }
        try await transport.append(.failure(.init(message: "boom")))
        try await wait { session.timeline(for: "c").lastSequence == 5002 }
    }

    func testNothingIsLetGoWhileAnAnswerIsBeingWritten() async throws {
        let (session, transport) = try await open(5000)
        try await wait { isLive(session) }
        let reader = UUID()
        session.setReading(true, earlierPartOf: "c", reader: reader)
        await loadAll(session)
        try await transport.append(.turnStarted(turn: "t"))
        try await transport.append(.itemStarted(.init(item: "i", turn: "t", kind: .text, headline: "")))
        try await wait { session.timeline(for: "c").isStreaming }
        session.setReading(false, earlierPartOf: "c", reader: reader)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
        try await transport.append(.itemCompleted(
            .init(item: "i", status: .ok, headline: "", durationMs: 1, text: "Done")))
        try await wait { session.timeline(for: "c").hasEarlier }
    }

    func testWhatSomeoneWentToReadStaysThoughItWasAboutToBeLetGo() async throws {
        let (session, transport) = try await open(5000)
        try await wait { isLive(session) }
        let reader = UUID()
        session.setReading(true, earlierPartOf: "c", reader: reader)
        await loadAll(session)
        await transport.hold(.subscribe)
        session.setReading(false, earlierPartOf: "c", reader: reader)
        try await waitFor { await transport.requests(of: .subscribe).count == 2 }
        // Asked for, and not here yet.
        session.setReading(true, earlierPartOf: "c", reader: reader)
        try await transport.append(.failure(.init(message: "boom")))
        await transport.release()
        try await wait { session.timeline(for: "c").lastSequence == 5001 && isLive(session) }
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
        XCTAssertEqual(session.timeline(for: "c").beginnings, 1)
    }

    func testWhatItTookToFillTheViewIsNotLetGo() async throws {
        let (session, transport) = try await open(5000)
        try await wait { isLive(session) }
        // Nobody scrolled: the view had room for more.
        await loadAll(session)
        try await transport.append(.failure(.init(message: "boom")))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
    }

    func testEarlierPartsAreLetGoAfterABreakToo() async throws {
        let (session, transport) = try await open(5000)
        try await wait { isLive(session) }
        let reader = UUID()
        session.setReading(true, earlierPartOf: "c", reader: reader)
        await loadAll(session)
        await transport.disconnect()
        try await wait { !isLive(session) }
        session.setReading(false, earlierPartOf: "c", reader: reader)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
        await transport.reconnect()
        try await wait { session.timeline(for: "c").hasEarlier }
    }

    func testALoadFromBeforeAConversationWasClosedDoesNotHoldUpTheNext() async throws {
        let (session, transport) = try await open(3000)
        try await wait { isLive(session) }
        await transport.hold(.history)
        let old = Task { await session.loadEarlier("c") }
        try await wait { session.loadingEarlier.contains("c") }
        await session.close("c")
        session.open("c")
        try await wait { isLive(session) }
        XCTAssertTrue(session.loadingEarlier.isEmpty)
        let first = session.timeline(for: "c").firstSequence
        await transport.release()
        await old.value
        XCTAssertEqual(session.timeline(for: "c").firstSequence, first)
        await loadAll(session)
        XCTAssertFalse(session.timeline(for: "c").hasEarlier)
    }

    func testALongTranscriptIsNotKeptOnceClosed() async throws {
        let (session, _) = try await open(5000)
        try await wait { isLive(session) }
        await session.close("c")
        XCTAssertNotNil(session.timelines["c"])
        session.open("c")
        try await wait { isLive(session) }
        await loadAll(session)
        await session.close("c")
        XCTAssertNil(session.timelines["c"])
        session.open("c")
        try await wait { isLive(session) }
        XCTAssertEqual(session.timeline(for: "c").firstSequence, 5000 - 1023)
    }

    func testAMessageTheServerTookIsNotLeftInDoubtByALongBreak() async throws {
        let (session, transport) = try await open(3000)
        try await wait { isLive(session) }
        await transport.hold(.send)
        let sent = Task { try? await session.send("Took it?", to: "c") }
        try await waitFor { await transport.requests(of: .send).count == 1 }
        await transport.disconnect()
        _ = await sent.value
        // Logged long after the break began, and followed by more than the newest part holds.
        for _ in 0..<1000 { try await transport.append(.failure(.init(message: "boom"))) }
        await transport.release()
        for _ in 0..<3000 { try await transport.append(.failure(.init(message: "boom"))) }
        await transport.reconnect()
        try await wait { isLive(session) }
        let copies = session.timeline(for: "c").entries.compactMap { entry -> ConversationMessageEntry? in
            if case .userMessage(let message) = entry, message.text == "Took it?" { message } else { nil }
        }
        XCTAssertEqual(copies.map(\.delivery), [.delivered])
    }

    private func waitFor(line: UInt = #line, _ condition: () async -> Bool) async throws {
        for _ in 0..<2000 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out", line: line)
    }
}
