#if os(macOS)
import AppKit
@testable import MyTermCore
@testable import MyTermUI
import SwiftUI
import XCTest

/// Scrolls a real window through a long conversation.
@MainActor
final class ConversationEarlierOfflineTests: XCTestCase {
    private func log(turns: Int) -> [ConversationSequencedEvent] {
        let author = ConversationAuthor(clientId: "a", name: "Mac", kind: .mac)
        var events: [ConversationEvent] = [.created(.init(
            id: "c", title: "Long", agent: .claude, model: "m", baseFolder: "/tmp", folder: "/tmp",
            updatedAt: "2027-01-01T00:00:00Z"))]
        for turn in 0..<turns {
            events.append(.userMessage(.init(message: "m\(turn)", text: "Question \(turn)", author: author, delivery: .delivered)))
            events.append(.turnStarted(turn: "t\(turn)"))
            for item in 0..<8 {
                events.append(.itemStarted(.init(item: "i\(turn)-\(item)", turn: "t\(turn)", kind: .tool, headline: "Step \(item)", tool: "Bash")))
                events.append(.itemCompleted(.init(item: "i\(turn)-\(item)", status: .ok, headline: "Step \(item)", durationMs: 1)))
            }
            let text = (0...(turn * 7 % 9)).map { "Answer \(turn), paragraph \($0). " + String(repeating: "Some more words. ", count: turn * 5 % 23) }
                .joined(separator: "\n\n")
            events.append(.itemStarted(.init(item: "a\(turn)", turn: "t\(turn)", kind: .text, headline: "")))
            events.append(.itemCompleted(.init(item: "a\(turn)", status: .ok, headline: "", durationMs: 1, text: text)))
            events.append(.turnCompleted(.init(turn: "t\(turn)", status: .completed, durationMs: 1, toolCalls: 8)))
        }
        return events.enumerated().map { .init(seq: $0.offset + 1, event: $0.element) }
    }

    private struct Shown {
        let model: ConversationViewModel
        let session: ConversationSession
        let transport: ScriptedConversationTransport
        let window: NSWindow

        /// The one on screen now: the transcript gets a new one when it starts again.
        @MainActor var scroll: NSScrollView {
            func find(_ view: NSView) -> NSScrollView? {
                (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
            }
            return window.contentView.flatMap(find) ?? NSScrollView()
        }

        /// The texts on screen and how far down they are.
        @MainActor var texts: [String: CGFloat] {
            var found: [String: CGFloat] = [:]
            func walk(_ view: NSView) {
                if let text = view as? NSTextView {
                    let y = text.convert(text.bounds, to: scroll).minY
                    if y > -20, y < scroll.bounds.height { found[String(text.string.prefix(30))] = y }
                }
                view.subviews.forEach(walk)
            }
            walk(scroll)
            return found
        }

        @MainActor func scrollUp(_ distance: Int32) throws {
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                              wheel1: distance, wheel2: 0, wheel3: 0))
            scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
        }
    }

    private func settle(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private func until(_ what: String, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { await settle(0.02) }
        XCTAssertTrue(condition(), what, line: line)
    }

    private func show(turns: Int = 400, sendsLatest: Bool = true) async throws -> Shown {
        // Nothing scrolls while the screen is off.
        try XCTSkipIf(CGDisplayIsAsleep(CGMainDisplayID()) != 0, "Turn the screen on to run this test.")
        let transport = ScriptedConversationTransport(events: log(turns: turns))
        await transport.setSendsLatest(sendsLatest)
        let session = ConversationSession(transport: transport, client: .init(name: "Test", kind: .test),
                                          trimDelay: .milliseconds(50))
        let model = ConversationViewModel(
            session: session, conversationID: "c", baseFolder: "/tmp", serverName: "Studio",
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ConversationTranscript(model: model).frame(width: 900, height: 700))
        window.orderFrontRegardless()
        addTeardownBlock { @MainActor in window.close() }
        let started = Task { await model.activate() }
        addTeardownBlock { started.cancel() }
        await until("the conversation loads") { model.isLive }
        await settle(0.5)
        return Shown(model: model, session: session, transport: transport, window: window)
    }

    private func assertAtTheEnd(_ shown: Shown, line: UInt = #line) {
        XCTAssertTrue(shown.model.isPinnedToBottom, line: line)
        XCTAssertNotNil(shown.texts["Answer 399, paragraph 0. Some "] ?? shown.texts["Question 399"],
                        "\(shown.texts)", line: line)
    }

    func testItOpensAtTheEndWithOnlyTheNewestPart() async throws {
        let shown = try await show()
        assertAtTheEnd(shown)
        XCTAssertEqual(shown.model.timeline?.hasEarlier, true)
        let subscribed = await shown.transport.requests(of: .subscribe).count
        let asked = await shown.transport.requests(of: .history).count
        XCTAssertEqual([subscribed, asked], [1, 0])
    }

    func testAnOlderServersHistoryShowsOnceAndAtTheEnd() async throws {
        let shown = try await show(sendsLatest: false)
        assertAtTheEnd(shown)
        XCTAssertEqual(shown.model.transcript.count, 1_200)
        XCTAssertEqual(shown.model.timeline?.hasEarlier, false)
    }

    func testWhatIsBeingReadStaysWhereItIsAsEarlierPartsComeIn() async throws {
        let shown = try await show()
        var parts = 0
        var steps = 0
        while parts < 3, steps < 400 {
            steps += 1
            let first = shown.model.timeline?.firstSequence
            let before = shown.texts
            try shown.scrollUp(300)
            // Looked at each time round the run loop, which is at least as often as it is drawn.
            var moved: Set<Int> = []
            for _ in 0..<12 {
                await settle(0.004)
                for (text, y) in shown.texts {
                    if let old = before[text] { moved.insert(Int((y - old).rounded())) }
                }
            }
            XCTAssertTrue(moved.allSatisfy { (-2...302).contains($0) }, "step \(steps) moved \(moved.sorted())")
            XCTAssertFalse(shown.model.isPinnedToBottom)
            if shown.model.timeline?.firstSequence != first { parts += 1 }
        }
        XCTAssertEqual(parts, 3)
        // Each part is asked for when it is nearly reached, not right after the one before.
        XCTAssertGreaterThan(steps, 60)
    }

    func testBackAtTheEndTheEarlierPartsAreLetGo() async throws {
        let shown = try await show()
        let newest = try XCTUnwrap(shown.model.timeline?.firstSequence)
        try shown.scrollUp(600)
        await until("it is being read") { !shown.model.isPinnedToBottom }
        for _ in 0..<3 { await shown.session.loadEarlier("c") }
        await settle(0.3)
        let most = try XCTUnwrap(shown.model.timeline?.firstSequence)
        XCTAssertLessThan(most, newest - 2_000)
        XCTAssertFalse(shown.model.isPinnedToBottom)
        while !shown.model.isPinnedToBottom { try shown.scrollUp(-2_000); await settle(0.02) }
        await until("the earlier parts are let go") { shown.model.timeline?.firstSequence == newest }
        for _ in 0..<20 {
            await settle(0.01)
            XCTAssertFalse(shown.texts.isEmpty, "the view is blank")
        }
        assertAtTheEnd(shown)
        XCTAssertTrue(shown.model.isLive)
    }
}
#endif
