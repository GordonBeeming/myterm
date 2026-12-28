import Foundation
import XCTest
@testable import MyTermCore

final class SessionNavigationTests: XCTestCase {
    private let folderID = WorkspaceFolderID()
    private let workspaceID = WorkspaceID()
    private let groupID = TabGroupID()

    private func projection(_ tabs: [RemoteTabProjection]) -> RemoteWorkspaceProjection {
        RemoteWorkspaceProjection(folders: [RemoteFolderProjection(id: folderID, title: "Client", color: .blue)],
            workspaces: [RemoteWorkspaceItem(id: workspaceID, title: "API work", folderID: folderID,
                isPinned: false, color: nil, emoji: nil, preferences: nil,
                groups: [RemoteTabGroupProjection(id: groupID, selectedTabID: tabs[0].id, tabs: tabs)])])
    }

    private func tab(_ title: String, activity: AgentActivity? = nil, time: Double = 0) -> RemoteTabProjection {
        RemoteTabProjection(id: TabID(), title: title, kind: .terminal,
            terminalSessionID: TerminalSessionID(), workingDirectory: URL(fileURLWithPath: "/src/service"),
            agentActivity: activity, agentActivityDate: Date(timeIntervalSince1970: time))
    }

    func testSearchIncludesFolderWorkspaceTitleAndPathWithoutDuplicatingDestinations() {
        let a = tab("Codex review"), b = tab("Claude implementation")
        let source = projection([a, b])
        let results = SessionNavigationItem.items(in: source, query: "client API codex service")
        XCTAssertEqual(results.map(\.id), [a.id])
        XCTAssertEqual(results.first?.workspaceID, workspaceID)
        XCTAssertEqual(results.first?.groupID, groupID)
        XCTAssertTrue(SessionNavigationItem.items(in: source, query: "missing").isEmpty)
    }

    func testInboxKeepsReadQuestionsAndSortsRecentAttentionAheadOfWorkingTabs() {
        let question = tab("Question", activity: .awaitingInput, time: 20)
        let finished = tab("Finished", activity: .finished, time: 10)
        let working = tab("Working", activity: .working, time: 30)
        let source = projection([working, finished, question])
        XCTAssertEqual(SessionNavigationItem.items(in: source, attentionOnly: true).map(\.id),
                       [question.id, finished.id])
        XCTAssertEqual(SessionNavigationItem.items(in: source).map(\.id),
                       [question.id, finished.id, working.id])
        let readQuestion = tab("Read question", activity: AgentActivity.awaitingInput.afterReading, time: 40)
        XCTAssertEqual(SessionNavigationItem.items(in: projection([readQuestion]), attentionOnly: true).count, 1)
        let answered = tab("Read question", activity: .working, time: 50)
        XCTAssertTrue(SessionNavigationItem.items(in: projection([answered]), attentionOnly: true).isEmpty)
    }

    func testEmptyQuickJumpUsesActualRecencyButInboxUsesEventTime() {
        let first = tab("Terminal first", time: 10)
        let recent = tab("Terminal recent", time: 20)
        let question = tab("Question", activity: .awaitingInput, time: 30)
        let newerQuestion = tab("New question", activity: .awaitingInput, time: 40)
        let source = projection([first, question, recent, newerQuestion])
        XCTAssertEqual(SessionNavigationItem.items(in: source, prioritizeAttention: false,
            recentTabIDs: [recent.id, first.id]).map(\.id),
            [question.id, newerQuestion.id, recent.id, first.id])
        XCTAssertEqual(SessionNavigationItem.items(in: source, query: "Terminal", prioritizeAttention: false,
            recentTabIDs: [recent.id]).map(\.id), [first.id, recent.id],
            "Searching uses existing tab order, not unrelated focus history")
        XCTAssertEqual(SessionNavigationItem.items(in: source, recentTabIDs: [question.id]).prefix(2).map(\.id),
            [newerQuestion.id, question.id], "Inbox ordering uses host attention dates, not local recency")
    }

    func testMailInboxRetainsReadSessionsBelowNewAttention() {
        let read = tab("Read", activity: nil, time: 5)
        let newQuestion = tab("New question", activity: .awaitingInput, time: 40)
        let working = tab("Working", activity: .working, time: 30)
        let rows = SessionNavigationItem.items(in: projection([read, working, newQuestion]))
        XCTAssertEqual(rows.map(\.id), [newQuestion.id, working.id, read.id])
        XCTAssertEqual(rows.count, 3, "Reading clears attention, not the session's inbox row")
    }

    func testReadingAFinishedRowDoesNotMoveIt() {
        let ids = (finished: TabID(), question: TabID(), working: TabID())
        func rows(finishedCook: AgentActivity?) -> [TabID] {
            let tabs = [
                RemoteTabProjection(id: ids.working, title: "Working", kind: .terminal, terminalSessionID: nil,
                    agentActivity: .working, agentActivityDate: Date(timeIntervalSince1970: 5), agentStatus: .working),
                RemoteTabProjection(id: ids.question, title: "Question", kind: .terminal, terminalSessionID: nil,
                    agentActivity: .awaitingInput, agentActivityDate: Date(timeIntervalSince1970: 10),
                    agentStatus: .awaitingInput),
                RemoteTabProjection(id: ids.finished, title: "Finished", kind: .terminal, terminalSessionID: nil,
                    agentActivity: finishedCook, agentActivityDate: Date(timeIntervalSince1970: 20),
                    agentStatus: .finished),
            ]
            return SessionNavigationItem.items(in: projection(tabs)).map(\.id)
        }
        let unread = rows(finishedCook: .finished)
        XCTAssertEqual(unread, [ids.finished, ids.question, ids.working])
        XCTAssertEqual(rows(finishedCook: AgentActivity.finished.afterReading), unread,
                       "Reading clears the cook, not the agent's status, so the row stays put")
    }

    func testGroupingUsesStatusAndLayoutNamesEachGroup() {
        let working = RemoteTabProjection(id: TabID(), title: "W", kind: .terminal, terminalSessionID: nil,
            agentActivity: .working, agentStatus: .working)
        let done = RemoteTabProjection(id: TabID(), title: "D", kind: .terminal, terminalSessionID: nil,
            agentActivity: nil, agentStatus: .finished)
        let items = SessionNavigationItem.items(in: projection([working, done]))
        XCTAssertEqual(SessionInboxSection.layout(of: items, grouped: true), [[working.id], [done.id]])
        XCTAssertEqual(SessionInboxSection.layout(of: items, grouped: false), [[done.id, working.id]])
    }

    func testOlderHostProjectionWithoutDateStillDecodes() throws {
        let source = tab("Old host", activity: .awaitingInput)
        let data = try JSONEncoder().encode(source)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "agentActivityDate")
        let decoded = try JSONDecoder().decode(RemoteTabProjection.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.agentActivityDate)
        XCTAssertEqual(decoded.agentActivity, .awaitingInput)
    }

    /// Filtering destinations must not turn folder membership into a tab or search-result count.
    func testFolderCountIncludesEmptyWorkspacesAndIsIndependentOfSearchAndFolderNames() throws {
        let wanted = tab("Wanted")
        let base = projection([wanted, tab("Other"), tab("Third")])
        let otherFolder = WorkspaceFolderID()
        let emptyID = WorkspaceID()
        /// An empty group list contributes membership without creating a navigation row.
        func emptyWorkspace(_ id: WorkspaceID, folder: WorkspaceFolderID?) -> RemoteWorkspaceItem {
            RemoteWorkspaceItem(id: id, title: "Empty", folderID: folder, isPinned: false,
                                color: nil, emoji: nil, groups: [])
        }
        let folders = base.folders + [RemoteFolderProjection(id: otherFolder, title: "Client", color: .red)]
        let unrelated = [emptyWorkspace(WorkspaceID(), folder: otherFolder), emptyWorkspace(WorkspaceID(), folder: nil)]
        let source = RemoteWorkspaceProjection(folders: folders,
            workspaces: base.workspaces + [emptyWorkspace(emptyID, folder: folderID)] + unrelated)
        let match = try XCTUnwrap(SessionNavigationItem.items(in: source, query: "Wanted").first)
        XCTAssertEqual(match.folderWorkspaceCount, 2, "Count workspaces, including empty ones, rather than matching tabs")
        XCTAssertTrue(match.subtitleWithFolderCount.hasPrefix("Client (2) · API work"))
        XCTAssertTrue(match.accessibleSubtitle.hasPrefix("Client, workspaces: 2 · API work"))
        XCTAssertTrue(match.subtitle.hasPrefix("Client · API work"))
        XCTAssertTrue(SessionNavigationItem.items(in: source, query: "2").isEmpty,
                      "The displayed count does not change the text searched")
        let moved = RemoteWorkspaceProjection(folders: folders,
            workspaces: base.workspaces + [emptyWorkspace(emptyID, folder: otherFolder)] + unrelated)
        XCTAssertEqual(SessionNavigationItem.items(in: moved, query: "Wanted").first?.folderWorkspaceCount, 1)
    }

    func testInboxSectionsSplitWorkingFromDoneAndKeepTheInboxOrder() {
        let working = tab("Working", activity: .working, time: 30)
        let question = tab("Question", activity: .awaitingInput, time: 20)
        let finished = tab("Finished", activity: .finished, time: 10)
        let idle = tab("Idle", activity: .ready, time: 40)
        let shell = tab("Shell")
        let items = SessionNavigationItem.items(in: projection([shell, idle, finished, question, working]))
        let sections = SessionInboxSection.group(items)
        XCTAssertEqual(sections.map(\.section), [.working, .done])
        XCTAssertEqual(sections[0].items.map(\.id), [working.id])
        XCTAssertEqual(sections[1].items.map(\.id),
                       items.map(\.id).filter { $0 != working.id },
                       "a question stays in Done, in the inbox's own order")
    }

    func testInboxSectionsLeaveOutAnEmptyWorkingGroup() {
        let items = SessionNavigationItem.items(in: projection([tab("Finished", activity: .finished)]))
        XCTAssertEqual(SessionInboxSection.group(items).map(\.section), [.done])
        XCTAssertTrue(SessionInboxSection.group([]).isEmpty)
    }

    func testInboxAgeIsShortAndNeverNegative() {
        let now = Date(timeIntervalSince1970: 100_000)
        XCTAssertEqual(SessionInboxSection.age(since: now.addingTimeInterval(5), now: now), "now")
        XCTAssertEqual(SessionInboxSection.age(since: now.addingTimeInterval(-59), now: now), "now")
        XCTAssertEqual(SessionInboxSection.age(since: now.addingTimeInterval(-240), now: now), "4m")
        XCTAssertEqual(SessionInboxSection.age(since: now.addingTimeInterval(-7200), now: now), "2h")
        XCTAssertEqual(SessionInboxSection.age(since: now.addingTimeInterval(-3 * 86400), now: now), "3d")
    }
}
