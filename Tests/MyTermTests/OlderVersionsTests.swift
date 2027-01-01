import Foundation
import MyTermCore
import XCTest
@testable import MyTerm

@MainActor
final class OlderVersionsTests: XCTestCase {
    private let session = UUID()
    private var held: [ServerHeldSession]?
    private var conversations: [ConversationSummary] = []
    private var answer = ServerMoveAnswer()
    private var moves: [ServerMoveRequest] = []
    private var statusFails = false

    private struct Unreachable: Error {}

    private var conversationsFail = false
    private var conversationsArePartial = false

    private func makeModel() -> OlderVersionsModel {
        OlderVersionsModel(sources: .init(
            status: { [unowned self] in
                if statusFails { throw Unreachable() }
                return ServerRestartStatus(state: .none, busy: 0, held: held)
            },
            conversations: { [unowned self] in
                if conversationsFail { throw Unreachable() }
                return conversations
            },
            tabs: { [:] },
            move: { [unowned self] request in
                moves.append(request)
                return answer
            },
            conversationsArePartial: { [unowned self] in conversationsArePartial }))
    }

    private func conversation(_ id: String, staying: String?) -> ConversationSummary {
        ConversationSummary(id: id, title: "Notes", agent: .claude, baseFolder: "/tmp", folder: "/tmp",
                            updatedAt: "2027-01-01T00:00:00Z", staying: staying)
    }

    func testAConfirmedMoveHappensThoughTheAlertHasAlreadyClosed() async throws {
        let model = makeModel()
        held = [ServerHeldSession(session: session, staying: "inputUnknown")]
        await model.refresh()
        model.requestMoveAll()
        let asked = try XCTUnwrap(model.pendingMove)
        // SwiftUI clears the presentation before the button's task gets to run.
        model.cancelMove()
        await model.confirmMove(asked)
        XCTAssertEqual(moves, [.listed(sessions: [session], conversations: [])])
    }

    func testOnlySomethingOnAnEarlierVersionCountsAsLeftOver() async {
        let model = makeModel()
        held = []
        await model.refresh()
        XCTAssertFalse(model.hasLeftovers)
        held = [ServerHeldSession(session: session, staying: "working")]
        await model.refresh()
        XCTAssertTrue(model.hasLeftovers)
        held = []
        conversations = [conversation("a", staying: "awaitingInput")]
        await model.refresh()
        XCTAssertTrue(model.hasLeftovers)
    }

    func testAServerWithNoListShowsNothing() async {
        let model = makeModel()
        await model.refresh()
        XCTAssertEqual(model.list?.isShown, false)
    }

    func testRowsLeaveAsTheyMoveAndThenItSaysEverythingIsCurrent() async {
        let model = makeModel()
        held = [ServerHeldSession(session: session, heldBy: "1.9.38", staying: "working")]
        conversations = [conversation("a", staying: "inputUnknown"), conversation("b", staying: nil)]
        await model.refresh()
        XCTAssertEqual(model.list?.rows.map(\.target), [.terminal(session), .conversation("a")])
        XCTAssertEqual(model.list?.canMoveAny, true)

        held = []
        conversations = [conversation("a", staying: nil)]
        await model.refresh()
        XCTAssertEqual(model.list?.rows, [])
        XCTAssertEqual(model.list?.isShown, true)
        XCTAssertEqual(model.list?.isCurrent, true)
    }

    func testAListThatWasCutSaysHowManyMore() {
        let list = OlderVersionList(terminals: [], heldConversations: nil, conversations: [], tabs: [:],
                                    total: 7, trouble: "ledgerHeld")
        XCTAssertEqual(list.unlisted, 7)
        XCTAssertFalse(list.isCurrent)
        XCTAssertEqual(list.trouble, "Nothing can be moved right now.")
    }

    func testAnUnfinishedUpdateSaysWhatToDo() {
        let list = OlderVersionList(terminals: [], heldConversations: nil, conversations: [], tabs: [:],
                                    trouble: "updateUnfinished")
        XCTAssertEqual(list.trouble, "Nothing can be moved until the server update finishes. "
            + "Check for a server update to finish it.")
    }

    func testConversationsAreListedBeforeTheServerListsTerminalsButNeverReadAsAllCurrent() async {
        let model = makeModel()
        conversations = [conversation("a", staying: "working")]
        await model.refresh()
        XCTAssertEqual(model.list?.rows.map(\.target), [.conversation("a")])
        XCTAssertEqual(model.list?.isShown, true)
        conversations = []
        await model.refresh()
        XCTAssertEqual(model.list?.isShown, false)
    }

    func testConversationsThatCannotBeAskedAboutNeverReadAsAllCurrent() async {
        let model = makeModel()
        held = []
        conversationsFail = true
        await model.refresh()
        XCTAssertEqual(model.list?.isShown, true)
        XCTAssertEqual(model.list?.isCurrent, false)
        conversationsFail = false
        await model.refresh()
        XCTAssertEqual(model.list?.isCurrent, true)
    }

    /// What appears after the question is not something the person agreed to move.
    func testMoveAllMovesOnlyWhatTheQuestionCounted() async {
        let model = makeModel()
        held = [ServerHeldSession(session: session, staying: "inputUnknown")]
        conversations = [conversation("a", staying: "recentInput"), conversation("busy", staying: "working")]
        await model.refresh()
        model.requestMoveAll()
        XCTAssertEqual(model.pendingMove?.question, "Move 2 tabs now?")
        held?.append(ServerHeldSession(session: UUID(), staying: "inputUnknown"))
        await model.refresh()
        await model.confirmMove()
        XCTAssertEqual(moves, [.listed(sessions: [session], conversations: ["a"])])
    }

    func testOnlyAFreshCompleteAnswerSaysEverythingHasMoved() async {
        let model = makeModel()
        held = []
        await model.refresh()
        XCTAssertEqual(model.list?.isCurrent, true)
        statusFails = true
        await model.refresh()
        XCTAssertEqual(model.list?.isCurrent, false)
        XCTAssertEqual(model.list?.doubt, "The server isn’t answering. Trying again.")
        statusFails = false
        conversationsArePartial = true
        await model.refresh()
        XCTAssertEqual(model.list?.isCurrent, false)
        XCTAssertEqual(model.list?.isShown, true)
        conversationsArePartial = false
        await model.refresh()
        XCTAssertEqual(model.list?.isCurrent, true)
        XCTAssertEqual(OlderVersionList(terminals: [], heldConversations: nil, conversations: [], tabs: [:],
                                        trouble: "ledgerUnreadable").isCurrent, false)
    }

    func testAServerThatStopsAnsweringKeepsTheLastList() async {
        let model = makeModel()
        held = [ServerHeldSession(session: session)]
        await model.refresh()
        statusFails = true
        await model.refresh()
        XCTAssertEqual(model.list?.rows.count, 1)
        XCTAssertNil(model.problem)
    }

    private func heldModel(_ codes: [String]) async -> (OlderVersionsModel, [OlderVersionRow]) {
        let model = makeModel()
        held = codes.map { ServerHeldSession(session: UUID(), staying: $0) }
        await model.refresh()
        return (model, model.list?.rows ?? [])
    }

    func testASingleTabAsksOnceForEachKindOfLoss() async {
        let (model, rows) = await heldModel(["inputUnknown", "inputUnknown", "screenIncomplete"])
        await model.requestMove(rows[0])
        XCTAssertEqual(moves, [])
        XCTAssertEqual(model.pendingMove?.warning, "Anything typed but not sent in this tab will be lost.")
        model.cancelMove()
        XCTAssertEqual(moves, [])

        await model.requestMove(rows[0])
        await model.confirmMove()
        await model.requestMove(rows[0])
        XCTAssertNil(model.pendingMove, "asked once for this tab")
        // A yes for one tab says nothing about another.
        await model.requestMove(rows[1])
        XCTAssertNotNil(model.pendingMove)
        XCTAssertEqual(moves, [rows[0].moveRequest, rows[0].moveRequest])

        await model.requestMove(rows[2])
        XCTAssertEqual(model.pendingMove?.warning,
                       "Anything typed but not sent in this tab will be lost. Some screen history will be lost too.")
    }

    func testMovingAllAlwaysAsksAndSaysHowMany() async {
        let (model, rows) = await heldModel(["inputUnknown", "recentInput", "working"])
        await model.requestMove(rows[0])
        await model.confirmMove()
        model.requestMoveAll()
        XCTAssertEqual(model.pendingMove?.question, "Move 2 tabs now?")
        XCTAssertEqual(moves.count, 1)
        await model.confirmMove()
        model.requestMoveAll()
        XCTAssertNotNil(model.pendingMove)
        guard case .terminal(let first) = rows[0].target, case .terminal(let second) = rows[1].target else {
            return XCTFail("terminal rows")
        }
        XCTAssertEqual(moves.last, .listed(sessions: [first, second], conversations: []))
    }

    func testARefusedMoveNamesItsTab() async {
        let (model, rows) = await heldModel(["inputUnknown"])
        answer = ServerMoveAnswer(sessions: [.init(id: "x", staying: "programRunning")])
        await model.requestMove(rows[0])
        await model.confirmMove()
        XCTAssertEqual(model.problem, "Terminal not open on this Mac wasn’t moved. A program is running.")

        answer = ServerMoveAnswer(error: "The server did not get to the sessions. Try again.")
        model.requestMoveAll()
        await model.confirmMove()
        XCTAssertEqual(model.problem, "The server did not get to the sessions. Try again.")
    }

    func testTheExplanationMentionsReturnOnlyWhenATabNeedsIt() async {
        let (model, _) = await heldModel(["working"])
        XCTAssertEqual(model.list?.explanation, "These move by themselves once they’re idle.")
        held = [ServerHeldSession(session: session, staying: "inputUnknown")]
        await model.refresh()
        XCTAssertEqual(model.list?.explanation.contains("needs one more Return, or Move Now."), true)
    }

    func testAnEarlierVersionThatWillNotLeaveIsSaidPlainly() {
        let list = OlderVersionList(terminals: [], heldConversations: nil, conversations: [], tabs: [:],
                                    didNotLeave: ["1.9.38"])
        XCTAssertEqual(list.lingering, "The earlier version is empty but is still running.")
    }
}
