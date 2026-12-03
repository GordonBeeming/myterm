import Foundation
import Observation
import XCTest
import MyTermCore
@testable import MyTerm

/// What reaches SwiftUI. A write that changes nothing, or that only feeds the next launch, must not
/// make every view that reads the model draw again.
@MainActor
final class InvalidationTests: XCTestCase {
    private final class Flag: @unchecked Sendable { var fired = false }

    /// Whether `write` notifies something that read through `read`.
    private func notifies(reading read: () -> Void, after write: () -> Void) -> Bool {
        let flag = Flag()
        withObservationTracking(read) { flag.fired = true }
        write()
        return flag.fired
    }

    private func makeModel() throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("myterm-invalidation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false
        )
    }

    private func pane(_ model: AppModel) throws -> (WorkspaceID, TabGroupID, TabID) {
        let workspace = model.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        return (workspace.id, group.id, group.selectedTabID)
    }

    func testAMutationThatChangesNothingDoesNotBumpTheStateVersion() throws {
        let model = try makeModel()
        let (workspaceID, groupID, tabID) = try pane(model)
        let directory = URL(fileURLWithPath: "/tmp/project", isDirectory: true)
        model.perform {
            try model.store.updateTerminalWorkingDirectory(
                workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, workingDirectory: directory
            )
        }
        let version = model.stateVersion

        model.perform {
            try model.store.updateTerminalWorkingDirectory(
                workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, workingDirectory: directory
            )
        }

        XCTAssertEqual(model.stateVersion, version)
    }

    func testARealMutationBumpsTheStateVersion() throws {
        let model = try makeModel()
        let version = model.stateVersion

        model.perform { try model.store.renameWorkspace(model.store.selectedWorkspaceID, title: "Renamed") }

        XCTAssertEqual(model.stateVersion, version + 1)
    }

    func testACompanionMutationBumpsOnlyWhenTheStoreChanged() throws {
        let model = try makeModel()
        let version = model.stateVersion

        try model.performCompanionMutation { }
        XCTAssertEqual(model.stateVersion, version)

        try model.performCompanionMutation {
            try model.store.renameWorkspace(model.store.selectedWorkspaceID, title: "Renamed")
        }
        XCTAssertEqual(model.stateVersion, version + 1)
    }

    func testSavingRecentOutputDoesNotBumpTheStateVersionButStillNeedsSaving() throws {
        let model = try makeModel()
        let (workspaceID, groupID, tabID) = try pane(model)
        try model.store.flush()
        let version = model.stateVersion

        model.perform {
            try model.store.updateTerminalRecentText(
                workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, recentText: "fresh output"
            )
        }

        XCTAssertEqual(model.stateVersion, version)
        XCTAssertTrue(model.store.hasUnsavedChanges)
        try model.store.flush()
        XCTAssertFalse(model.store.hasUnsavedChanges)
    }

    func testRepeatedPerTabWritesDoNotNotifyObservers() throws {
        let model = try makeModel()
        let (_, _, tabID) = try pane(model)
        model.setIfChanged(\.liveAgentTabs, forTab: tabID, to: "claude")
        model.setIfChanged(\.foregroundAgentTabs, forTab: tabID, to: .claude)
        model.setIfChanged(\.agentAttention, forTab: tabID, to: .working)

        XCTAssertFalse(notifies(reading: { _ = model.liveAgentTabs }) {
            model.setIfChanged(\.liveAgentTabs, forTab: tabID, to: "claude")
        })
        XCTAssertFalse(notifies(reading: { _ = model.foregroundAgentTabs }) {
            model.setIfChanged(\.foregroundAgentTabs, forTab: tabID, to: .claude)
        })
        XCTAssertFalse(notifies(reading: { _ = model.agentAttention }) {
            model.setIfChanged(\.agentAttention, forTab: tabID, to: .working)
        })
        XCTAssertFalse(notifies(reading: { _ = model.claudeAccountTabs }) {
            model.setIfChanged(\.claudeAccountTabs, forTab: tabID, to: nil)
        }, "removing an entry that is not there changes nothing")
        XCTAssertTrue(notifies(reading: { _ = model.agentAttention }) {
            model.setIfChanged(\.agentAttention, forTab: tabID, to: .finished)
        })
    }

    func testARepeatedAgentReportDoesNotNotifyObservers() throws {
        let model = try makeModel()
        let (workspaceID, groupID, tabID) = try pane(model)
        let report = AgentActivityReport(agent: "claude", activity: .working)
        model.recordAgentPresence(report, workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID)

        XCTAssertFalse(notifies(reading: { _ = model.liveAgentTabs; _ = model.claudeAccountTabs }) {
            model.recordAgentPresence(report, workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID)
        })
    }

    func testRetiringTheSameConversationTwiceNotifiesOnce() throws {
        let model = try makeModel()
        let (_, _, tabID) = try pane(model)

        XCTAssertTrue(notifies(reading: { _ = model.retiredAgentSessions }) {
            model.retireAgentSession("session-1", forTab: tabID)
        })
        XCTAssertFalse(notifies(reading: { _ = model.retiredAgentSessions }) {
            model.retireAgentSession("session-1", forTab: tabID)
        })
    }

    func testAnInboxUpdateThatChangesNothingDoesNotNotifyObservers() throws {
        let model = try makeModel()
        let (_, _, tabID) = try pane(model)

        XCTAssertFalse(notifies(reading: { _ = model.agentInbox }) {
            model.updateAgentInbox { $0.markRead(tabID: tabID) }
        })
    }

    func testARowIgnoresWhatHappensInsideItsPanes() throws {
        let model = try makeModel()
        let (workspaceID, groupID, tabID) = try pane(model)
        let before = SidebarWorkspaceRowModel(workspace: model.selectedWorkspace, model: model)

        try model.store.updateTerminalWorkingDirectory(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
            workingDirectory: URL(fileURLWithPath: "/tmp/elsewhere", isDirectory: true)
        )
        try model.store.updateTerminalRecentText(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID, recentText: "output"
        )
        let after = SidebarWorkspaceRowModel(workspace: model.selectedWorkspace, model: model)

        XCTAssertEqual(before, after)
    }

    func testARowChangesWhenWhatItShowsChanges() throws {
        let model = try makeModel()
        let (workspaceID, _, tabID) = try pane(model)
        let before = SidebarWorkspaceRowModel(workspace: model.selectedWorkspace, model: model)

        model.perform { try model.store.renameWorkspace(workspaceID, title: "Renamed") }
        let renamed = SidebarWorkspaceRowModel(workspace: model.selectedWorkspace, model: model)
        XCTAssertNotEqual(before, renamed)

        model.setIfChanged(\.agentAttention, forTab: tabID, to: .awaitingInput)
        let attended = SidebarWorkspaceRowModel(workspace: model.selectedWorkspace, model: model)
        XCTAssertEqual(attended.attention, .awaitingInput)
        XCTAssertNotEqual(renamed, attended)
    }

    func testTheDropLayoutKeyIgnoresPaneChangesAndSeesMovesAndPins() throws {
        let model = try makeModel()
        model.createWorkspace()
        let (workspaceID, groupID, tabID) = try pane(model)
        let key = SidebarDropSlot.layoutKey(of: model.workspaces)

        try model.store.updateTerminalWorkingDirectory(
            workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
            workingDirectory: URL(fileURLWithPath: "/tmp/elsewhere", isDirectory: true)
        )
        model.perform { try model.store.renameWorkspace(workspaceID, title: "Renamed") }
        XCTAssertEqual(SidebarDropSlot.layoutKey(of: model.workspaces), key)

        model.setWorkspacePinned(workspaceID, isPinned: true)
        XCTAssertNotEqual(SidebarDropSlot.layoutKey(of: model.workspaces), key)
    }
}
