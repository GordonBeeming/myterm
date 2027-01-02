import Foundation
import XCTest
@testable import MyTermCore

enum ConversationFixture {
    static func data() throws -> Data {
        try Data(contentsOf: URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Conversation/basic-events.jsonl"))
    }

    static func events() throws -> [ConversationSequencedEvent] {
        try data().split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(ConversationSequencedEvent.self, from: Data($0))
        }
    }

    static let author = ConversationAuthor(clientId: "c", name: "Tester", kind: .test)
}

final class ConversationEventTests: XCTestCase {
    func testEveryFixtureLineDecodesAndOnlyTheFutureOneIsUnknown() throws {
        let events = try ConversationFixture.events()
        XCTAssertEqual(events.map(\.seq), Array(1...27))
        let unknown = events.compactMap { entry -> String? in
            if case .unknown(let type, _) = entry.event { type } else { nil }
        }
        XCTAssertEqual(unknown, ["future.unknown"])
    }

    func testFixtureSurvivesEncodingAndDecodingAgain() throws {
        let events = try ConversationFixture.events()
        let again = try JSONDecoder().decode(
            [ConversationSequencedEvent].self, from: JSONEncoder().encode(events))
        XCTAssertEqual(again, events)
    }

    func testUnknownValuesAndFieldsAreKeptAndMissingOptionalsAreNil() throws {
        let json = #"{"type":"item.started","item":"i","turn":"t","kind":"hologram","headline":"H","later":1}"#
        let event = try JSONDecoder().decode(ConversationEvent.self, from: Data(json.utf8))
        XCTAssertEqual(event, .itemStarted(.init(item: "i", turn: "t", kind: .other("hologram"), headline: "H")))
    }

    func testAKnownEventThatCannotBeReadDoesNotStopThePage() throws {
        let json = #"{"seq":4,"event":{"type":"turn.started"}}"#
        let entry = try JSONDecoder().decode(ConversationSequencedEvent.self, from: Data(json.utf8))
        guard case .unknown(let type, _) = entry.event else { return XCTFail("\(entry.event)") }
        XCTAssertEqual(type, "turn.started")
    }

    func testRequestAndStatusFolderDecode() throws {
        let message = #"{"type":"message.user","message":"m","text":"t","author":{"clientId":"c","name":"n","kind":"mac"},"delivery":"queued","request":"r"}"#
        guard case .userMessage(let decoded) = try JSONDecoder().decode(
            ConversationEvent.self, from: Data(message.utf8)) else { return XCTFail() }
        XCTAssertEqual(decoded.request, "r")

        let status = #"{"type":"status.changed","status":{"folder":"/tmp/worktree"}}"#
        var timeline = ConversationTimeline(summary: .init(
            id: "c", title: "T", agent: .scripted, baseFolder: "/tmp", folder: "/tmp/demo",
            updatedAt: "2026-12-28T00:00:00Z"))
        timeline.apply(try JSONDecoder().decode(ConversationEvent.self, from: Data(status.utf8)), seq: 1)
        XCTAssertEqual(timeline.status.folder, "/tmp/worktree")
        XCTAssertEqual(timeline.summary?.folder, "/tmp/worktree")
    }

    func testOnlyABlockedConversationNeedsAPerson() {
        for blocked in [ConversationWaitingFor.permission, .question, .review] {
            XCTAssertTrue(ConversationState(kind: .waiting, waitingFor: blocked).needsPerson)
        }
        XCTAssertTrue(ConversationState(kind: .waiting).needsPerson)
        XCTAssertTrue(ConversationState(kind: .waiting, waitingFor: .other("signature")).needsPerson)
        XCTAssertFalse(ConversationState(kind: .waiting, waitingFor: .message).needsPerson)
        XCTAssertFalse(ConversationState(kind: .working).needsPerson)
        XCTAssertFalse(ConversationState.idle.needsPerson)
    }

    func testAConversationBelongsToExactlyTheFolderItWasStartedFor() throws {
        func summary(_ startFolder: String?) throws -> ConversationSummary {
            let extra = startFolder.map { #","startFolder":"\#($0)""# } ?? ""
            let json = #"{"id":"c","title":"T","agent":"claude","permissions":"ask","baseFolder":"/w","folder":"/w/x-worktree","state":{"kind":"idle"},"updatedAt":"2026-12-28T00:00:00Z","archived":false\#(extra)}"#
            return try JSONDecoder().decode(ConversationSummary.self, from: Data(json.utf8))
        }
        let project = try summary("/w/project")
        XCTAssertEqual(project.startFolder, "/w/project")
        XCTAssertTrue(project.belongs(toFolder: "/w/project"))
        XCTAssertTrue(project.belongs(toFolder: "/w/project/"))
        XCTAssertFalse(project.belongs(toFolder: "/w"))
        XCTAssertFalse(project.belongs(toFolder: "/w/project/sub"))
        XCTAssertFalse(project.belongs(toFolder: "/w/other"))
        XCTAssertTrue(try summary("/private/tmp/p").belongs(toFolder: "/tmp/p/"))
        XCTAssertTrue(try summary("/tmp/p").belongs(toFolder: "/private/tmp/p"))

        let older = try summary(nil)
        XCTAssertNil(older.startFolder)
        XCTAssertTrue(older.belongs(toFolder: "/w"))
        XCTAssertFalse(older.belongs(toFolder: "/w/x-worktree"))
    }

    func testFullAccessAndLevelsFromANewerServerDecode() throws {
        func options(_ extra: String) throws -> ConversationOptionsResult {
            let json = #"{"agents":[],"profiles":[],"defaults":{"agent":"codex"},"models":[],"reasonings":[]\#(extra)}"#
            return try JSONDecoder().decode(ConversationOptionsResult.self, from: Data(json.utf8))
        }
        let offered = try options(#","permissions":["ask","full","someday"]"#)
        XCTAssertEqual(offered.offeredPermissions, [.ask, .full, .other("someday")])
        XCTAssertEqual(offered.offeredPermissions.map(\.value), ["ask", "full", "someday"])
        let older = try options("")
        XCTAssertNil(older.permissions)
        XCTAssertEqual(older.offeredPermissions, [.ask, .plan, .skip])
        XCTAssertEqual(ConversationPermissions("full").value, "full")
    }

    func testFilesAndUnknownArtifactKindsAreGroupedApart() throws {
        var timeline = ConversationTimeline()
        let lines = [
            #"{"seq":1,"event":{"type":"artifact.added","artifact":"f","kind":"file","path":"/w/a b.md","name":"a b.md"}}"#,
            #"{"seq":2,"event":{"type":"artifact.added","artifact":"n","kind":"hologram","url":"https://example.com"}}"#,
            #"{"seq":3,"event":{"type":"artifact.added","artifact":"l","kind":"link","url":"https://example.com/l"}}"#,
        ]
        for line in lines {
            let entry = try JSONDecoder().decode(ConversationSequencedEvent.self, from: Data(line.utf8))
            timeline.apply(entry.event, seq: entry.seq)
        }
        XCTAssertEqual(timeline.artifacts.files.map(\.name), ["a b.md"])
        XCTAssertEqual(timeline.artifacts.files.first?.path, "/w/a b.md")
        XCTAssertEqual(timeline.artifacts.files.first?.url, "file:///w/a%20b.md")
        XCTAssertEqual(timeline.artifacts.other.map(\.artifact), ["n"])
        XCTAssertEqual(timeline.artifacts.links.map(\.artifact), ["l"])
    }

    func testDecisionsEncodeToTheContractShapes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(String(decoding: try encoder.encode(ConversationDecision.permission(.allowSession)),
                              as: UTF8.self), #"{"choice":"allowSession"}"#)
        XCTAssertEqual(String(decoding: try encoder.encode(ConversationDecision.question(choices: ["a"], text: "t")),
                              as: UTF8.self), #"{"choices":["a"],"text":"t"}"#)
    }
}

final class ConversationTimelineTests: XCTestCase {
    func testFixtureReducesToTheExpectedConversation() throws {
        var timeline = ConversationTimeline()
        timeline.apply(try ConversationFixture.events())

        XCTAssertEqual(timeline.lastSequence, 27)
        XCTAssertNil(timeline.needsCatchUp)
        XCTAssertEqual(timeline.entries.map(\.id), [
            "message:m1", "work:t1", "prompt:p1", "open:o1", "answer:i4", "message:m2", "settings:26",
        ])
        XCTAssertEqual(timeline.state, ConversationState(kind: .waiting, waitingFor: .message))
        XCTAssertEqual(timeline.agentSessionID, "sess-1")

        guard case .userMessage(let message) = timeline.entries[0] else { return XCTFail() }
        XCTAssertEqual(message.delivery, .delivered)
        XCTAssertEqual(message.author?.name, "Studio Mac")

        guard case .work(let work) = timeline.entries[1] else { return XCTFail() }
        XCTAssertFalse(work.isRunning)
        XCTAssertEqual(work.durationMs, 15200)
        XCTAssertEqual(work.toolCalls, 2)
        XCTAssertEqual(work.items.map(\.headline), ["Thought for 4s", "Read input.rs", "Ran cargo test input"])
        XCTAssertEqual(work.items.map(\.status), [.ok, .ok, .ok])

        guard case .prompt(let prompt) = timeline.entries[2] else { return XCTFail() }
        XCTAssertEqual(prompt.resolution?.by?.name, "iPhone")
        XCTAssertEqual(prompt.resolution?.label, "Allow once")

        guard case .answer(let answer) = timeline.entries[4] else { return XCTFail() }
        XCTAssertFalse(answer.isStreaming)
        XCTAssertTrue(answer.text.hasPrefix("The reader dropped bytes"))

        guard case .settingsNote(let note) = timeline.entries[6] else { return XCTFail() }
        XCTAssertEqual(note.text, "Model changed to script-2. The agent's cache starts again.")

        XCTAssertEqual(timeline.artifacts.pullRequests.map(\.artifact), ["a1"])
        XCTAssertEqual(timeline.artifacts.opened.map(\.artifact), ["a2"])
        XCTAssertTrue(timeline.artifacts.issues.isEmpty)
        XCTAssertEqual(timeline.status.contextUsed, 68000)
        XCTAssertEqual(timeline.status.branch, "main")
        XCTAssertEqual(timeline.status.model, "script-2")
        XCTAssertEqual(timeline.summary?.model, "script-2")
    }

    func testApplyingAgainChangesNothingAndAGapAsksForCatchUp() throws {
        let events = try ConversationFixture.events()
        var timeline = ConversationTimeline()
        timeline.apply(Array(events.prefix(10)))
        let entries = timeline.entries
        timeline.apply(Array(events.prefix(10)))
        XCTAssertEqual(timeline.entries, entries)

        timeline.apply(events[14].event, seq: events[14].seq)
        XCTAssertEqual(timeline.needsCatchUp, 10)
        XCTAssertEqual(timeline.entries, entries)

        timeline.apply(Array(events.dropFirst(10)))
        XCTAssertNil(timeline.needsCatchUp)
        var whole = ConversationTimeline()
        whole.apply(events)
        XCTAssertEqual(timeline.entries, whole.entries)
    }

    func testUpdatesSeparateRunsOfWorkWhileStreamingAndOnReplay() throws {
        var timeline = ConversationTimeline()
        var log: [ConversationSequencedEvent] = []
        func apply(_ event: ConversationEvent) {
            let next = ConversationSequencedEvent(seq: log.count + 1, event: event)
            log.append(next)
            timeline.apply(event, seq: next.seq)
        }
        func groups() -> [ConversationWorkGroup] {
            timeline.entries.compactMap { if case .work(let group) = $0 { group } else { nil } }
        }
        apply(.turnStarted(turn: "t"))
        for (index, count) in [1, 6, 1].enumerated() {
            let message = "m\(index)"
            apply(.itemStarted(.init(item: message, turn: "t", kind: .text, headline: "Progress update")))
            timeline.apply(.itemDelta(item: message, offset: 0, text: "Checking"), seq: nil)
            guard case .answer(let update) = timeline.entries.last else { return XCTFail() }
            XCTAssertEqual(update.text, "Checking")
            XCTAssertTrue(update.isStreaming)
            apply(.itemCompleted(.init(item: message, status: .ok, headline: "Progress update",
                                       text: "Checking step \(index)")))
            for number in 0..<count {
                let tool = "tool\(index)-\(number)"
                apply(.itemStarted(.init(item: tool, turn: "t", kind: .tool, headline: "Running")))
                if index != 2 {
                    apply(.itemCompleted(.init(item: tool, status: .ok, headline: "Ran")))
                }
            }
            if index == 1 {
                apply(.itemStarted(.init(item: "r", turn: "t", kind: .thinking, headline: "Thinking")))
                apply(.itemCompleted(.init(item: "r", status: .ok, headline: "Thought")))
            }
        }
        XCTAssertEqual(timeline.entries.map(\.id), [
            "answer:m0", "work:t:tool0-0", "answer:m1", "work:t:tool1-0", "answer:m2", "work:t:tool2-0",
        ])
        XCTAssertEqual(groups().map(\.isRunning), [false, false, true])
        XCTAssertEqual(groups().map(\.toolCalls), [1, 6, 1])
        XCTAssertEqual(groups()[1].items.last?.kind, .thinking)
        apply(.turnCompleted(.init(turn: "t", status: .interrupted, durationMs: 5000, toolCalls: 8)))
        XCTAssertEqual(groups().map(\.isRunning), [false, false, false])
        XCTAssertEqual(groups().map(\.toolCalls), [1, 6, 1])
        XCTAssertEqual(groups().map(\.status), [nil, nil, .interrupted])
        XCTAssertEqual(groups().map(\.turnDurationMs), [nil, nil, 5000])
        var replay = ConversationTimeline()
        replay.apply(log)
        XCTAssertEqual(replay.entries, timeline.entries)
    }

    func testAnOverlappingToolFinishesInItsOriginalGroup() {
        var timeline = ConversationTimeline()
        timeline.apply(.itemStarted(.init(item: "one", turn: "t", kind: .tool, headline: "First")), seq: 1)
        timeline.apply(.itemStarted(.init(item: "a", turn: "t", kind: .text, headline: "Update")), seq: 2)
        timeline.apply(.itemStarted(.init(item: "two", turn: "t", kind: .tool, headline: "Second")), seq: 3)
        let time = Date(timeIntervalSince1970: 123)
        timeline.apply(.itemCompleted(.init(item: "one", status: .ok, headline: "Done")), seq: 4, at: time)
        guard case .work(let first) = timeline.entries.first,
              case .work(let second) = timeline.entries.last else { return XCTFail() }
        XCTAssertEqual(timeline.time(of: .work(first)), time)
        XCTAssertFalse(first.isRunning)
        XCTAssertEqual(first.items.first?.headline, "Done")
        XCTAssertTrue(second.isRunning)
        XCTAssertEqual(second.headline, "Second")
    }

    func testChildWorkStaysWithItsParentAcrossAnUpdate() {
        var timeline = ConversationTimeline()
        timeline.apply(.itemStarted(.init(item: "task", turn: "t", kind: .tool, headline: "Explore")), seq: 1)
        timeline.apply(.itemStarted(.init(item: "a", turn: "t", kind: .text, headline: "Update")), seq: 2)
        timeline.apply(.itemStarted(.init(item: "b", turn: "t", kind: .tool, headline: "Test")), seq: 3)
        timeline.apply(.itemStarted(.init(item: "child", turn: "t", kind: .text, headline: "Read",
                                          parent: "task")), seq: 4)
        timeline.apply(.itemCompleted(.init(item: "b", status: .ok, headline: "Tested")), seq: 5)
        timeline.apply(.stateChanged(.init(kind: .working, headline: "Explore")), seq: 6)
        guard case .work(let first) = timeline.entries.first,
              case .work(let second) = timeline.entries.last else { return XCTFail() }
        XCTAssertEqual(first.items.map(\.id), ["task", "child"])
        XCTAssertTrue(first.isRunning)
        XCTAssertEqual(second.items.map(\.id), ["b"])
        XCTAssertFalse(second.isRunning)
        XCTAssertNil(second.headline)
    }

    func testDeltasStreamByByteOffset() {
        var timeline = ConversationTimeline()
        timeline.apply(.turnStarted(turn: "t"), seq: 1)
        timeline.apply(.itemStarted(.init(item: "a", turn: "t", kind: .text, headline: "Answer")), seq: 2)
        timeline.apply(.itemDelta(item: "a", offset: 0, text: "Héllo"), seq: nil)
        timeline.apply(.itemDelta(item: "a", offset: 5, text: "ignored"), seq: nil)
        timeline.apply(.itemDelta(item: "a", offset: 6, text: " there"), seq: nil)
        guard case .answer(let answer) = timeline.entries.last else { return XCTFail() }
        XCTAssertEqual(answer.text, "Héllo there")
        XCTAssertTrue(answer.isStreaming)

        timeline.apply(.turnCompleted(.init(turn: "t", status: .interrupted)), seq: 3)
        guard case .answer(let done) = timeline.entries.last else { return XCTFail() }
        XCTAssertFalse(done.isStreaming)
    }

    func testAWaitingMessageStaysLastAndLandsWhereTheAgentTookIt() {
        var timeline = ConversationTimeline()
        func user(_ id: String) -> ConversationEvent {
            .userMessage(.init(message: id, text: id, author: ConversationFixture.author, delivery: .queued))
        }
        func answer(_ id: String) -> ConversationEvent {
            .itemStarted(.init(item: id, turn: "t", kind: .text, headline: "Answer"))
        }
        var seq = 0
        func apply(_ event: ConversationEvent) {
            seq += 1
            timeline.apply(event, seq: seq)
        }
        // Sent to an agent at rest it is on its way straight in, whatever its delivery says.
        apply(user("m0"))
        XCTAssertEqual(timeline.settledEntries.map(\.id), ["message:m0"])
        apply(.messageDelivery(message: "m0", delivery: .delivered))
        timeline = ConversationTimeline()
        seq = 0
        apply(.stateChanged(.init(kind: .working)))
        apply(.turnStarted(turn: "t"))
        apply(user("m1"))
        apply(user("m2"))
        apply(answer("a1"))
        XCTAssertEqual(timeline.settledEntries.map(\.id), ["answer:a1"])
        XCTAssertEqual(timeline.waitingMessages.map(\.id), ["m1", "m2"])
        XCTAssertEqual(timeline.entries.map(\.id), ["answer:a1", "message:m1", "message:m2"])

        // Steered and handed back, it is still waiting.
        apply(.messageDelivery(message: "m1", delivery: .steering))
        apply(.messageDelivery(message: "m1", delivery: .queued))
        XCTAssertEqual(timeline.waitingMessages.map(\.id), ["m1", "m2"])

        apply(.messageDelivery(message: "m1", delivery: .steering))
        apply(.messageDelivery(message: "m1", delivery: .delivered))
        apply(answer("a2"))
        XCTAssertEqual(timeline.entries.map(\.id),
                       ["answer:a1", "message:m1", "answer:a2", "message:m2"])

        // Between turns it goes on waiting, and so does one that joins it there.
        apply(.stateChanged(.init(kind: .waiting, waitingFor: .message)))
        apply(user("m3"))
        XCTAssertEqual(timeline.waitingMessages.map(\.id), ["m2", "m3"])
        apply(.messageDelivery(message: "m3", delivery: .undelivered))
        timeline.addLocalMessage(id: "m4", text: "m4")
        XCTAssertEqual(timeline.waitingMessages.map(\.id), ["m2", "m4"])
        timeline.markLocalMessage(id: "m4", delivery: .undelivered)

        // On its way into the next turn it has its place, which being delivered does not change.
        apply(.messageDelivery(message: "m2", delivery: .sending))
        apply(.turnStarted(turn: "t2"))
        apply(.messageDelivery(message: "m2", delivery: .delivered))
        XCTAssertEqual(timeline.settledEntries.map(\.id),
                       ["answer:a1", "message:m1", "answer:a2", "message:m3", "message:m2", "work:t2",
                        "message:m4"])
        XCTAssertEqual(timeline.waitingMessages, [])
    }

    func testAMessageSteeredTooLateGoesAboveTheTurnItGets() {
        var timeline = ConversationTimeline()
        var seq = 0
        func apply(_ event: ConversationEvent) {
            seq += 1
            timeline.apply(event, seq: seq)
        }
        func log(_ id: String, request: String? = nil) {
            apply(.userMessage(.init(message: id, text: id, author: ConversationFixture.author,
                                     delivery: .queued, request: request)))
        }
        // Written at rest, and logged after another client's message had started a turn.
        timeline.addLocalMessage(id: "r1", text: "m1")
        apply(.stateChanged(.init(kind: .working)))
        apply(.turnStarted(turn: "t1"))
        apply(.itemStarted(.init(item: "i1", turn: "t1", kind: .tool, headline: "Run")))
        log("m1", request: "r1")
        log("m2")
        XCTAssertEqual(timeline.waitingMessages.map(\.id), ["m1", "m2"])
        for id in ["m1", "m2"] { apply(.messageDelivery(message: id, delivery: .steering)) }
        apply(.turnCompleted(.init(turn: "t1", status: .completed)))
        apply(.turnStarted(turn: "t2"))
        for id in ["m1", "m2"] { apply(.messageDelivery(message: id, delivery: .delivered)) }
        XCTAssertEqual(timeline.entries.map(\.id), ["work:t1", "message:m1", "message:m2", "work:t2"])
    }

    func testBackgroundWorkIsReadAndLeftOutWhenThereIsNone() throws {
        let json = #"{"kind":"waiting","waitingFor":"message","background":[{"id":"b","kind":"command","title":"Tests","startedAt":1000},{"id":"n","kind":"new","title":""}]}"#
        let state = try JSONDecoder().decode(ConversationState.self, from: Data(json.utf8))
        XCTAssertEqual(state.background, [
            .init(id: "b", kind: .command, title: "Tests", startedAt: 1000), .init(id: "n", kind: .other("new"), title: ""),
        ])
        XCTAssertEqual(try JSONDecoder().decode(ConversationState.self, from: JSONEncoder().encode(state)), state)
        XCTAssertTrue(state.worksInBackground)
        XCTAssertFalse(state.isInTurn)
        XCTAssertFalse(state.needsPerson)

        let quiet = try JSONDecoder().decode(ConversationState.self, from: Data(#"{"kind":"idle"}"#.utf8))
        XCTAssertEqual(quiet, .idle)
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(quiet), as: UTF8.self), #"{"kind":"idle"}"#)
    }

    func testAPendingSendIsMatchedByItsRequestBeforeItsText() {
        let client = ConversationClientInfo(name: "Tester", kind: .test)
        var timeline = ConversationTimeline(localClient: client)
        timeline.addLocalMessage(id: "r1", text: "same")
        timeline.addLocalMessage(id: "r2", text: "same")
        func logged(_ message: String, request: String?) -> ConversationEvent {
            .userMessage(.init(message: message, text: "same", author: ConversationFixture.author,
                               delivery: .delivered, request: request))
        }
        func pending() -> [String] {
            timeline.entries.compactMap {
                if case .userMessage(let entry) = $0, entry.author == nil { entry.id } else { nil }
            }
        }

        timeline.apply(logged("m1", request: "r2"), seq: 1)
        XCTAssertEqual(pending(), ["r1"])
        timeline.apply(logged("m2", request: "someone-else"), seq: 2)
        XCTAssertEqual(pending(), ["r1"], "another send's message is not ours, whatever its text")
        timeline.apply(logged("m3", request: nil), seq: 3)
        XCTAssertEqual(pending(), [])
    }

    func testAnOffsetOfZeroRestartsAStreamingAnswer() {
        var timeline = ConversationTimeline()
        timeline.apply(.turnStarted(turn: "t"), seq: 1)
        timeline.apply(.itemStarted(.init(item: "a", turn: "t", kind: .text, headline: "Answer")), seq: 2)
        timeline.apply(.itemDelta(item: "a", offset: 0, text: "Hel"), seq: nil)
        timeline.apply(.itemDelta(item: "a", offset: 0, text: "Hello wor"), seq: nil)
        timeline.apply(.itemDelta(item: "a", offset: 9, text: "ld"), seq: nil)
        guard case .answer(let answer) = timeline.entries.last else { return XCTFail() }
        XCTAssertEqual(answer.text, "Hello world")
    }

    func testASubagentsTextStaysInTheWorkGroup() {
        var timeline = ConversationTimeline()
        timeline.apply(.turnStarted(turn: "t"), seq: 1)
        timeline.apply(.itemStarted(.init(item: "task", turn: "t", kind: .tool, headline: "Explore")), seq: 2)
        timeline.apply(.itemStarted(.init(item: "child", turn: "t", kind: .text, headline: "Answer",
                                          parent: "task")), seq: 3)
        timeline.apply(.itemDelta(item: "child", offset: 0, text: "searching"), seq: nil)
        timeline.apply(.itemCompleted(.init(item: "child", status: .ok, headline: "Found it",
                                            text: "searching")), seq: 4)
        XCTAssertEqual(timeline.entries.map(\.id), ["work:t"])
        guard case .work(let work) = timeline.entries.first else { return XCTFail() }
        XCTAssertEqual(work.items.map(\.id), ["task", "child"])
        XCTAssertEqual(work.items.last?.parent, "task")
        XCTAssertEqual(work.items.last?.headline, "Found it")
        XCTAssertEqual(work.toolCalls, 1)
    }

    func testDetailAskedForBeforeAnItemCompletedIsMarkedStale() {
        var timeline = ConversationTimeline()
        timeline.apply(.turnStarted(turn: "t"), seq: 1)
        for (seq, item) in [(2, "a"), (3, "b"), (4, "c")] {
            timeline.apply(.itemStarted(.init(item: item, turn: "t", kind: .tool, headline: "Run")), seq: seq)
        }
        timeline.details["a"] = .loading
        timeline.details["b"] = .loaded(.init(item: "b", text: "partial"), raw: false)
        for (seq, item) in [(5, "a"), (6, "b"), (7, "c")] {
            timeline.apply(.itemCompleted(.init(item: item, status: .ok, headline: "Ran")), seq: seq)
        }
        XCTAssertEqual(timeline.staleDetails, ["a", "b"])
    }

    func testEachStatusReplacesTheLast() {
        var timeline = ConversationTimeline()
        timeline.apply(.statusChanged(.init(worktree: "w", branch: "a")), seq: 1)
        timeline.apply(.statusChanged(.init(branch: "main")), seq: 2)
        XCTAssertNil(timeline.status.worktree)
        XCTAssertEqual(timeline.status.branch, "main")
    }

    func testARunningTurnShowsItsLiveHeadline() {
        var timeline = ConversationTimeline()
        timeline.apply(.turnStarted(turn: "t"), seq: 1)
        timeline.apply(.itemStarted(.init(item: "i", turn: "t", kind: .tool, headline: "Run tests")), seq: 2)
        timeline.apply(.itemHeadline(item: "i", headline: "Running 3 tests"), seq: nil)
        guard case .work(let work) = timeline.entries.first else { return XCTFail() }
        XCTAssertTrue(work.isRunning)
        XCTAssertEqual(work.headline, "Running 3 tests")
        XCTAssertEqual(work.items.first?.headline, "Running 3 tests")
        XCTAssertNil(work.items.first?.status)
    }
}
