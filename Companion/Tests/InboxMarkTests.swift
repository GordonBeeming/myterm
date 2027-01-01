import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTermCompanion

/// The read and dismiss marks behind the inbox's blue dot and swipe-to-dismiss.
@MainActor
final class InboxMarkTests: XCTestCase {
    private let tabID = TabID(rawValue: UUID())
    private let start = Date(timeIntervalSince1970: 1_000)

    private func tab(_ activity: AgentActivity?, at date: Date?) -> RemoteTabProjection {
        RemoteTabProjection(id: tabID, title: "agent", kind: .terminal,
                            terminalSessionID: TerminalSessionID(rawValue: UUID()),
                            agentActivity: activity, agentActivityDate: date)
    }

    func testAReadQuestionStaysReadUntilTheAgentDoesSomethingNew() {
        let scene = SceneModel()
        let question = tab(.awaitingInput, at: start)
        scene.markInboxRowRead(question)
        XCTAssertTrue(scene.isInboxRowRead(question))
        XCTAssertFalse(scene.isInboxRowRead(tab(.awaitingInput, at: start.addingTimeInterval(1))),
                       "A newer question is unread again")
    }

    func testADismissedFinishedRowStaysHiddenWhenTheReadTurnsItReady() {
        let scene = SceneModel()
        scene.dismissInboxRow(tab(.finished, at: start))
        let ready = tab(.ready, at: start)
        scene.pruneInboxMarks([ready])
        XCTAssertTrue(scene.isInboxRowDismissed(ready))
    }

    func testADismissedRowComesBackWhenTheAgentStartsWorking() {
        let scene = SceneModel()
        scene.dismissInboxRow(tab(.finished, at: start))
        // Working does not move the activity date, so the state change alone must end the mark.
        let working = tab(.working, at: start)
        XCTAssertFalse(scene.isInboxRowDismissed(working))
    }

    func testWithoutDatesAMarkEndsOnceTheAgentWorksAndDoesNotReturn() {
        let scene = SceneModel()
        scene.markInboxRowRead(tab(.finished, at: nil))
        scene.dismissInboxRow(tab(.finished, at: nil))
        scene.pruneInboxMarks([tab(.working, at: nil)])
        let finishedAgain = tab(.finished, at: nil)
        scene.pruneInboxMarks([finishedAgain])
        XCTAssertFalse(scene.isInboxRowRead(finishedAgain), "An older host's second finish is unread")
        XCTAssertFalse(scene.isInboxRowDismissed(finishedAgain))
    }
}
