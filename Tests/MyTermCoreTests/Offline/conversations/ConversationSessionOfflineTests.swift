import Foundation
import XCTest
@testable import MyTermCore

/// Holds a write back, as a transport waiting its turn does.
private actor HeldTransport: ConversationTransport {
    nonisolated let script: ScriptedConversationTransport
    nonisolated var events: AsyncStream<ConversationTransportEvent> { script.events }
    nonisolated var isRelayed: Bool { script.isRelayed }
    private var heldKind: ConversationRequestKind?
    private var waiting: CheckedContinuation<Void, Never>?

    init(_ script: ScriptedConversationTransport) { self.script = script }

    func hold(_ kind: ConversationRequestKind) { heldKind = kind }

    func release() {
        heldKind = nil
        waiting?.resume()
        waiting = nil
    }

    func send(_ frame: ConversationFrame) async throws {
        if frame.kind == heldKind?.rawValue {
            await withCheckedContinuation { waiting = $0 }
        }
        try await script.send(frame)
    }
}

@MainActor
final class ConversationSessionOfflineTests: XCTestCase {
    private func start(pageSize: Int = 5, timeout: Duration = .seconds(5))
        async throws -> (ConversationSession, ScriptedConversationTransport) {
        let transport = try ScriptedConversationTransport(jsonl: ConversationFixture.data(), pageSize: pageSize)
        let session = ConversationSession(
            transport: transport, client: .init(name: "Tester", kind: .test), timeout: timeout)
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        try await wait { if case .ready = session.connection { true } else { false } }
        return (session, transport)
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out", file: file, line: line)
        throw ConversationSessionError.timedOut
    }

    private func messages(_ session: ConversationSession) -> [ConversationMessageEntry] {
        session.timeline(for: "conv-1").entries.compactMap {
            if case .userMessage(let message) = $0 { message } else { nil }
        }
    }

    func testCatchUpPagesUntilLiveThenFollowsPushes() async throws {
        let (session, transport) = try await start()
        await transport.setSendsLatest(false)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        XCTAssertEqual(session.timeline(for: "conv-1").lastSequence, 27)
        let subscribes = await transport.requests(of: .subscribe)
        XCTAssertEqual(subscribes.count, 6)

        try await transport.append(.failure(.init(message: "boom")))
        try await wait { session.timeline(for: "conv-1").lastSequence == 28 }
    }

    func testImagesGoWithTheMessageOrAreNamedInItsTextForAnOlderServer() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        let images = [ConversationImage(name: "Image 1", path: "/tmp/a.png")]
        try await session.send("see [Image 1]", images: images, to: "conv-1")
        try await wait { messages(session).last?.text == "see [Image 1]" && messages(session).last?.author != nil }
        XCTAssertEqual(messages(session).last?.images, images)

        await transport.setFeatures([])
        await transport.disconnect()
        await transport.reconnect()
        try await wait { session.liveConversations.contains("conv-1") && !session.supports(ConversationFeature.images) }
        try await session.send("see [Image 1]", images: images, to: "conv-1")
        let sends = await transport.requests(of: .send)
        let sent = try JSONDecoder().decode(ConversationRequest.Send.self, from: XCTUnwrap(sends.last).payload)
        XCTAssertNil(sent.images)
        XCTAssertEqual(sent.text, "see [Image 1]\n\n[Image 1]: /tmp/a.png")
    }

    func testAGapInPushesSubscribesAgain() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        try await transport.push(.failure(.init(message: "ahead")), seq: 40)
        try await wait { session.liveConversations.contains("conv-1") }
        for _ in 0..<1000 {
            if await transport.requests(of: .subscribe).count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let subscribes = await transport.requests(of: .subscribe)
        XCTAssertEqual(subscribes.count, 2)
        let after = try JSONDecoder().decode(ConversationRequest.Subscribe.self, from: subscribes[1].payload).after
        XCTAssertEqual(after, 27)
    }

    func testADroppedSubscriberSubscribesAgainFromTheLastSequence() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        try await transport.dropSubscriber()
        try await transport.append(.failure(.init(message: "missed")))
        try await wait { session.timeline(for: "conv-1").lastSequence == 28 }
        try await wait { session.liveConversations.contains("conv-1") }
        let subscribes = await transport.requests(of: .subscribe)
        let last = try XCTUnwrap(subscribes.last)
        XCTAssertEqual(subscribes.count, 2)
        XCTAssertEqual(try JSONDecoder().decode(ConversationRequest.Subscribe.self, from: last.payload).after, 27)
        XCTAssertNil(session.protocolProblem)
        XCTAssertTrue(session.subscriptionProblems.isEmpty)
    }

    func testAHostRestartSaysHelloAgainResubscribesAndLeavesAPendingSendUncertain() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await transport.dropReply(to: .send)
        await transport.dropReply(to: .interrupt)
        let interrupting = Task { try await session.interrupt("conv-1") }
        for _ in 0..<1000 {
            if await !transport.requests(of: .interrupt).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Not following, so the logged message is not pushed back before the host goes.
        await session.close("conv-1")
        let sending = Task { try await session.send("risky", to: "conv-1") }
        for _ in 0..<1000 {
            if await !transport.requests(of: .send).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }

        try await transport.restartHost()
        for task in [interrupting, sending] {
            do {
                try await task.value
                XCTFail("expected the request to fail")
            } catch {
                XCTAssertEqual(error as? ConversationSessionError, .disconnected)
            }
        }
        XCTAssertEqual(messages(session).last?.delivery, .uncertain)
        try await wait { if case .ready = session.connection { true } else { false } }
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }

        let subscribed = await transport.requests(of: .subscribe).count
        try await transport.restartHost()
        // The restart can finish between two polls, so wait for what it leaves behind.
        for _ in 0..<1000 {
            if await transport.requests(of: .subscribe).count > subscribed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await wait { session.liveConversations.contains("conv-1") }
        let subscribes = await transport.requests(of: .subscribe)
        XCTAssertEqual(subscribes.count, subscribed + 1)
        let last = try XCTUnwrap(subscribes.last)
        XCTAssertEqual(try JSONDecoder().decode(ConversationRequest.Subscribe.self, from: last.payload).after, 28)
        let hellos = await transport.requests(of: .hello)
        XCTAssertEqual(hellos.count, 3)
        let sends = await transport.requests(of: .send)
        XCTAssertEqual(sends.count, 1)
    }

    func testHelloRefusedWhileTheHostRestartsIsRetried() async throws {
        let transport = ScriptedConversationTransport(events: try ConversationFixture.events())
        await transport.refuseHellos(2)
        let session = ConversationSession(transport: transport, client: .init(name: "T", kind: .test))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        try await wait { if case .ready = session.connection { true } else { false } }
        let hellos = await transport.requests(of: .hello)
        XCTAssertEqual(hellos.count, 3)
    }

    func testHelloRefusedForTheWholeWindowIsReported() async throws {
        let transport = ScriptedConversationTransport(events: try ConversationFixture.events())
        await transport.refuseHellos(.max)
        let session = ConversationSession(transport: transport, client: .init(name: "T", kind: .test),
                                          helloRetryWindow: .milliseconds(100))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        try await wait { if case .failed = session.connection { true } else { false } }
        XCTAssertEqual(session.connection, .failed("This MyTerm server needs updating to use conversations."))
    }

    private func sendOutcome(_ code: ConversationErrorCode) async throws -> ConversationDelivery? {
        let (session, transport) = try await start(pageSize: 256)
        await transport.answerWithError(to: .send, code: code)
        do {
            try await session.send("risky", to: "conv-1")
            XCTFail("expected the send to fail")
        } catch {}
        return messages(session).last?.delivery
    }

    func testOnlyADefiniteRefusalShowsASendAsUndelivered() async throws {
        let refused = try await sendOutcome(.invalid)
        XCTAssertEqual(refused, .undelivered)
        let lost = try await sendOutcome(.internalError)
        XCTAssertEqual(lost, .uncertain)
    }

    private func errorFrame(_ id: String) throws -> ConversationFrame {
        try ConversationFrameCodec.frame(.error, ConversationErrorReply(
            id: id, code: .internalError, message: "The conversation service stopped."))
    }

    func testAHostLostUnderAPendingSendSaysHelloOnceAndTheLogSettlesTheMessage() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await session.close("conv-1")
        await transport.dropReply(to: .send)
        let sending = Task { try await session.send("risky", to: "conv-1") }
        let id = try await withheld(.send, number: 1, from: transport)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        let subscribed = await transport.requests(of: .subscribe).count

        // What a relay says, in order, with nothing between.
        session.handle(.frame(try errorFrame(id)))
        session.handle(.frame(try errorFrame("")))

        do {
            try await sending.value
            XCTFail("expected the send to fail")
        } catch {}
        try await wait {
            session.liveConversations.contains("conv-1")
                && self.messages(session).filter { $0.text == "risky" }.map(\.delivery) == [.delivered]
        }
        try await Task.sleep(for: .milliseconds(50))
        let hellos = await transport.requests(of: .hello)
        XCTAssertEqual(hellos.count, 2)
        let subscribes = await transport.requests(of: .subscribe)
        XCTAssertEqual(subscribes.count, subscribed + 1)
        let sends = await transport.requests(of: .send)
        XCTAssertEqual(sends.count, 1)
    }

    func testEndingAsksAnEarlierServerToStopTheBackgroundWorkToo() async throws {
        func asked(_ features: [String], listing: Bool = true) async throws -> [[Bool?]] {
            let transport = try ScriptedConversationTransport(jsonl: ConversationFixture.data())
            await transport.setFeatures(features)
            let session = ConversationSession(transport: transport, client: .init(name: "Tester", kind: .test))
            session.start()
            addTeardownBlock { @MainActor in session.stop() }
            try await wait { if case .ready = session.connection { true } else { false } }
            if listing { _ = try await session.list() }
            try await session.end("conv-1")
            return try await transport.requests(of: .interrupt)
                .map { try JSONDecoder().decode(ConversationRequest.Interrupt.self, from: $0.payload) }
                .map { [$0.end, $0.background] }
        }
        let current = try await asked([ConversationFeature.end, ConversationFeature.stopBackground])
        XCTAssertEqual(current, [[true, nil]])
        // Without the list, an earlier server may be the one that has it.
        let unlisted = try await asked([ConversationFeature.end, ConversationFeature.stopBackground], listing: false)
        XCTAssertEqual(unlisted, [[true, nil], [nil, true]])
        let earlier = try await asked([ConversationFeature.stopBackground])
        XCTAssertEqual(earlier, [[true, nil], [nil, true]])
        let first = try await asked([])
        XCTAssertEqual(first, [[true, nil]])
    }

    func testAnInternalErrorFromAHealthyHostResetsNothing() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await transport.answerWithError(to: .interrupt, code: .internalError)
        do {
            try await session.interrupt("conv-1")
            XCTFail("expected the request to fail")
        } catch {}
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(session.liveConversations.contains("conv-1"))
        let hellos = await transport.requests(of: .hello)
        XCTAssertEqual(hellos.count, 1)
    }

    func testRefusedMessagesDoNotKeepClosedTranscriptsAndOutliveThem() async throws {
        let (session, transport) = try await start(pageSize: 256)
        for index in 0..<10 {
            await transport.answerWithError(to: .send, code: .invalid)
            session.open("other-\(index)")
            do { try await session.send("refused \(index)", to: "other-\(index)") } catch {}
            await session.close("other-\(index)")
        }
        XCTAssertEqual(session.timelines.count, 8)
        XCTAssertNil(session.timelines["other-0"])
        session.open("other-0")
        let kept = session.timeline(for: "other-0").entries.compactMap {
            if case .userMessage(let message) = $0 { message.text } else { nil }
        }
        XCTAssertEqual(kept, ["refused 0"])
    }

    /// The id of the request of this kind that is waiting for the reply the script withheld.
    private func withheld(_ kind: ConversationRequestKind, number: Int,
                          from transport: ScriptedConversationTransport) async throws -> String {
        for _ in 0..<1000 {
            let requests = await transport.requests(of: kind)
            if requests.count == number, let frame = requests.last {
                let body = try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any]
                return try XCTUnwrap(body?["id"] as? String)
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw ConversationSessionError.timedOut
    }

    func testAGapAheadOfAnEmptyPageIsAskedForAgain() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await session.close("conv-1")
        await transport.dropReply(to: .subscribe)
        session.open("conv-1")
        let id = try await withheld(.subscribe, number: 2, from: transport)

        session.handle(.frame(try ConversationFrameCodec.frame(.event, ConversationEventPush(
            conversation: "conv-1", seq: 40, event: .failure(.init(message: "ahead"))))))
        session.handle(.frame(try ConversationFrameCodec.frame(.ok, ConversationOkReply(
            id: id, result: ConversationPage(events: [], head: 27, live: true)))))

        try await wait { session.liveConversations.contains("conv-1") }
        XCTAssertNil(session.subscriptionProblems["conv-1"])
        let subscribes = await transport.requests(of: .subscribe)
        XCTAssertEqual(subscribes.count, 3)
    }

    func testAListSnapshotDoesNotOverwriteTheUpdateBehindIt() async throws {
        let (session, transport) = try await start()
        let listed = try await session.list()
        let older = try XCTUnwrap(listed.first)
        var newer = older
        newer.title = "Renamed"
        await transport.dropReply(to: .list)
        let listing = Task { try await session.list() }
        let id = try await withheld(.list, number: 2, from: transport)

        session.handle(.frame(try ConversationFrameCodec.frame(.ok, ConversationOkReply(
            id: id, result: ConversationListResult(conversations: [older])))))
        session.handle(.frame(try ConversationFrameCodec.frame(
            .listUpdate, ConversationListUpdate(summary: newer))))

        _ = try await listing.value
        XCTAssertEqual(session.conversations.first?.title, "Renamed")
    }

    func testACallersSendIDFindsTheMessageBeforeAndAfterItIsLogged() async throws {
        let (session, transport) = try await start(pageSize: 256)
        await transport.answerWithError(to: .send, code: .invalid)
        do { try await session.send("hello", to: "conv-1", id: "mine") } catch {}
        XCTAssertEqual(messages(session).filter { $0.request == "mine" }.map(\.delivery), [.undelivered])

        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        try await session.send("hello", to: "conv-1", id: "mine")
        try await wait { self.messages(session).filter { $0.request == "mine" }.map(\.delivery) == [.delivered] }
        let sends = await transport.requests(of: .send)
        let ids = try sends.map {
            (try JSONSerialization.jsonObject(with: $0.payload) as? [String: Any])?["id"] as? String
        }
        XCTAssertEqual(ids, ["mine", "mine"])
    }

    func testAShortenedListIsReported() async throws {
        let (session, transport) = try await start()
        try await session.list()
        XCTAssertFalse(session.conversationsTruncated)
        await transport.truncateList(true)
        try await session.list()
        XCTAssertTrue(session.conversationsTruncated)
        await transport.truncateList(false)
        try await session.list()
        XCTAssertFalse(session.conversationsTruncated)
    }

    func testARequestThatTimedOutBeforeItWasWrittenIsNeverWritten() async throws {
        let transport = HeldTransport(try ScriptedConversationTransport(jsonl: ConversationFixture.data()))
        let session = ConversationSession(transport: transport, client: .init(name: "T", kind: .test),
                                          timeout: .milliseconds(100))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        try await wait { if case .ready = session.connection { true } else { false } }
        await transport.hold(.interrupt)
        do {
            try await session.interrupt("conv-1")
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? ConversationSessionError, .timedOut)
        }
        await transport.release()
        try await Task.sleep(for: .milliseconds(50))
        let written = await transport.script.requests(of: .interrupt)
        XCTAssertTrue(written.isEmpty)
    }

    func testRefreshingDetailKeepsTheOldUntilTheNewArrives() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await session.loadDetail("i3", in: "conv-1", raw: false)
        let old = session.timeline(for: "conv-1").details["i3"]
        try await transport.append(.itemCompleted(.init(item: "i3", status: .ok, headline: "Ran")))
        try await wait { session.timeline(for: "conv-1").staleDetails == ["i3"] }

        await transport.dropReply(to: .itemDetail)
        let refresh = Task { await session.loadDetail("i3", in: "conv-1", raw: false) }
        _ = try await withheld(.itemDetail, number: 2, from: transport)
        XCTAssertEqual(session.timeline(for: "conv-1").details["i3"], old)
        XCTAssertTrue(session.timeline(for: "conv-1").staleDetails.isEmpty)
        await transport.disconnect()
        await refresh.value
        guard case .failed = session.timeline(for: "conv-1").details["i3"] else { return XCTFail() }
    }

    func testClosedTranscriptsAreBoundedAndDropTheirDetail() async throws {
        let (session, _) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await session.loadDetail("i3", in: "conv-1", raw: true)
        await session.close("conv-1")
        XCTAssertEqual(session.timelines["conv-1"]?.details.isEmpty, true)
        XCTAssertEqual(session.timelines["conv-1"]?.lastSequence, 27)
        for index in 0..<8 {
            session.open("other-\(index)")
            await session.close("other-\(index)")
        }
        XCTAssertNil(session.timelines["conv-1"])
        XCTAssertEqual(session.timelines.count, 8)
    }

    func testReconnectResumesFromTheLastAppliedSequence() async throws {
        let (session, transport) = try await start(pageSize: 256)
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await transport.disconnect()
        try await wait { session.connection == .disconnected }
        XCTAssertTrue(session.liveConversations.isEmpty)
        try await transport.append(.failure(.init(message: "while away")))
        await transport.reconnect()
        try await wait { session.timeline(for: "conv-1").lastSequence == 28 }
        let subscribes = await transport.requests(of: .subscribe)
        let last = try XCTUnwrap(subscribes.last)
        XCTAssertEqual(try JSONDecoder().decode(ConversationRequest.Subscribe.self, from: last.payload).after, 27)
    }

    func testAnotherDeviceWithTheSameNameIsNotThisOne() async throws {
        let (session, transport) = try await start()
        let mine = ConversationAuthor(clientId: "scripted-client", name: "Tester", kind: .test)
        let other = ConversationAuthor(clientId: "other", name: "Tester", kind: .test)
        // A server from before this says nothing, and the name is all there is.
        XCTAssertTrue(session.isThisDevice(other))

        await transport.setClientIDs(["scripted-client", "its-other-name"])
        await transport.reconnect()
        try await wait { !session.isThisDevice(other) }
        XCTAssertTrue(session.isThisDevice(mine))
        // A renamed device still knows its own words.
        XCTAssertTrue(session.isThisDevice(.init(clientId: "its-other-name", name: "Old name", kind: .test)))
    }

    func testASentMessageAppearsOnce() async throws {
        let (session, _) = try await start()
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        try await session.send("hello", to: "conv-1")
        try await wait { self.messages(session).count == 3 }
        XCTAssertEqual(messages(session).last?.delivery, .delivered)
        XCTAssertEqual(messages(session).last?.author?.name, "Tester")
    }

    func testASendWithNoReplyBeforeTheDropIsUncertainAndNotResent() async throws {
        let (session, transport) = try await start(pageSize: 256)
        // Not opened yet, so the logged message is not pushed back before the drop.
        await transport.dropReply(to: .send)
        let sending = Task { try await session.send("risky", to: "conv-1") }
        for _ in 0..<1000 {
            if await !transport.requests(of: .send).isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await transport.disconnect()
        do {
            try await sending.value
            XCTFail("expected the send to fail")
        } catch {
            XCTAssertEqual(error as? ConversationSessionError, .disconnected)
        }
        XCTAssertEqual(messages(session).map(\.delivery), [.uncertain])

        await transport.reconnect()
        try await wait { if case .ready = session.connection { true } else { false } }
        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        // The log turns out to hold it, so the local copy gives way to the logged one.
        XCTAssertEqual(messages(session).filter { $0.text == "risky" }.map(\.delivery), [.delivered])
        let sends = await transport.requests(of: .send)
        XCTAssertEqual(sends.count, 1)
    }

    func testARequestThatIsNeverAnsweredTimesOut() async throws {
        let (session, transport) = try await start(timeout: .milliseconds(50))
        await transport.dropReply(to: .interrupt)
        do {
            try await session.interrupt("conv-1")
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? ConversationSessionError, .timedOut)
        }
    }

    func testListDetailOptionsFoldersAndErrors() async throws {
        let (session, _) = try await start()
        try await session.watchList(true)
        XCTAssertEqual(session.conversations.map(\.id), ["conv-1"])

        session.open("conv-1")
        try await wait { session.liveConversations.contains("conv-1") }
        await session.loadDetail("i3", in: "conv-1", raw: true)
        guard case .loaded(let detail, raw: true) = session.timeline(for: "conv-1").details["i3"] else {
            return XCTFail()
        }
        XCTAssertEqual(detail.item, "i3")

        let options = try await session.options(baseFolder: "/tmp")
        XCTAssertEqual(options.defaults.agent, .scripted)
        let folders = try await session.folders(in: "/tmp", filter: "dem")
        XCTAssertEqual(folders.entries.map(\.name), ["demo"])

        session.open("missing")
        try await wait { session.subscriptionProblems["missing"] != nil }
    }

    func testARepliesBiggerThanOneFrameArriveInParts() async throws {
        let big = String(repeating: "x", count: 100_000)
        let transport = ScriptedConversationTransport(
            events: try ConversationFixture.events(),
            details: ["i3": .init(item: "i3", text: big)])
        let session = ConversationSession(transport: transport, client: .init(name: "T", kind: .test))
        session.start()
        addTeardownBlock { @MainActor in session.stop() }
        try await wait { if case .ready = session.connection { true } else { false } }
        session.open("conv-1")
        await session.loadDetail("i3", in: "conv-1", raw: false)
        guard case .loaded(let detail, _) = session.timeline(for: "conv-1").details["i3"] else { return XCTFail() }
        XCTAssertEqual(detail.text, big)
    }
}
