@testable import MyTermCore
@testable import MyTermUI
import SwiftUI
import XCTest

/// Scrolls a long conversation on the device. The Mac has the same checks in its own tests.
@MainActor
final class ConversationEarlierPartsOfflineTests: XCTestCase {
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
            let text = "Answer \(turn). " + String(repeating: "Some more words. ", count: 3 + turn * 5 % 23)
            events.append(.itemStarted(.init(item: "a\(turn)", turn: "t\(turn)", kind: .text, headline: "")))
            events.append(.itemCompleted(.init(item: "a\(turn)", status: .ok, headline: "", durationMs: 1, text: text)))
            events.append(.turnCompleted(.init(turn: "t\(turn)", status: .completed, durationMs: 1, toolCalls: 8)))
        }
        return events.enumerated().map { .init(seq: $0.offset + 1, event: $0.element) }
    }

    private func find<V: UIView>(_ type: V.Type, in view: UIView, where matches: (V) -> Bool = { _ in true }) -> [V] {
        ((view as? V).map { matches($0) ? [$0] : [] } ?? []) + view.subviews.flatMap { find(type, in: $0, where: matches) }
    }

    /// The texts on screen and how far down the window they are.
    private func texts(in window: UIWindow) -> [String: CGFloat] {
        var found: [String: CGFloat] = [:]
        for text in find(UITextView.self, in: window) {
            let y = text.convert(text.bounds, to: window).minY
            if y > -20, y < window.bounds.height { found[String(text.text.prefix(12))] = y }
        }
        return found
    }

    private func scroll(in window: UIWindow) throws -> UIScrollView {
        try XCTUnwrap(find(UIScrollView.self, in: window) { !($0 is UITextView) && $0.bounds.height > 300 }.first)
    }

    private func settle(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    func testItOpensAtTheEndAndKeepsItsPlaceAsEarlierPartsComeAndGo() async throws {
        let transport = ScriptedConversationTransport(events: log(turns: 400))
        let session = ConversationSession(transport: transport, client: .init(name: "Test", kind: .test),
                                          trimDelay: .milliseconds(50))
        let model = ConversationViewModel(
            session: session, conversationID: "c", baseFolder: "/tmp", serverName: "Studio",
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: ConversationTranscript(model: model))
        window.makeKeyAndVisible()
        let started = Task { await model.activate() }
        defer {
            started.cancel()
            window.isHidden = true
        }
        for _ in 0..<500 where !model.isLive { await settle(0.02) }
        await settle(0.5)
        XCTAssertTrue(model.isPinnedToBottom)
        XCTAssertNotNil(texts(in: window)["Answer 399. "], "\(texts(in: window))")
        let asked = await transport.requests(of: .history).count
        XCTAssertEqual(asked, 0)
        let newest = try XCTUnwrap(model.timeline?.firstSequence)

        var parts = 0
        var steps = 0
        while parts < 3, steps < 600 {
            steps += 1
            let first = model.timeline?.firstSequence
            let before = texts(in: window)
            let view = try scroll(in: window)
            view.contentOffset.y -= 250
            var moved: Set<Int> = []
            for _ in 0..<8 {
                await settle(0.005)
                for (text, y) in texts(in: window) {
                    if let old = before[text] { moved.insert(Int((y - old).rounded())) }
                }
            }
            XCTAssertTrue(moved.allSatisfy { (-2...252).contains($0) }, "step \(steps) moved \(moved.sorted())")
            if model.timeline?.firstSequence != first { parts += 1 }
        }
        XCTAssertEqual(parts, 3)
        XCTAssertFalse(model.isPinnedToBottom)

        for _ in 0..<400 where !model.isPinnedToBottom {
            try scroll(in: window).contentOffset.y += 2_000
            let view = try scroll(in: window)
            view.contentOffset.y = min(view.contentOffset.y, view.contentSize.height + view.adjustedContentInset.bottom - view.bounds.height)
            await settle(0.02)
        }
        for _ in 0..<500 where model.timeline?.firstSequence != newest { await settle(0.02) }
        XCTAssertEqual(model.timeline?.firstSequence, newest)
        await settle(0.3)
        XCTAssertNotNil(texts(in: window)["Answer 399. "], "\(texts(in: window))")
    }
}
