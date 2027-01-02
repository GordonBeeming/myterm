import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

@MainActor
final class TerminalSnippetCommandTests: XCTestCase {
    private func makeModel() throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("myterm-snippet-command-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(applicationSupportDirectory: directory, terminalEngine: nil,
                                 startsTerminalProcesses: false, browserLauncherURL: nil)
        let suite = "snippet-command.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        model.terminalSnippetStore = DesktopTerminalSnippetStore(defaults: defaults)
        return model
    }

    func testSnippetSheetRecreationKeepsOriginalDestinationAfterItsTabCloses() throws {
        let model = try makeModel()
        model.createTerminalTab()
        let workspaceID = model.selectedWorkspace.id
        let original = try XCTUnwrap(model.selectedTab)
        model.isTerminalSnippetsPresented = true
        let before = TerminalSnippetsView(model: model)
        model.closeTab(original.id)
        XCTAssertNotEqual(model.selectedTab?.terminalSession?.id, original.terminalSession?.id,
                          "The closed terminal must have an actual neighboring replacement")
        // SwiftUI may call init again while retaining the sheet's edit state. Exercise the real
        // View initializer after the tab is closed, rather than testing a copied capture.
        let recreated = TerminalSnippetsView(model: model)
        XCTAssertEqual(recreated.destination, before.destination)
        XCTAssertEqual(recreated.destination.sessionID, original.terminalSession?.id)
        XCTAssertThrowsError(try recreated.destination.insert("do not redirect", into: model))
        model.isTerminalSnippetsPresented = false
        model.isTerminalSnippetsPresented = true
        XCTAssertEqual(TerminalSnippetsView(model: model).destination.sessionID, model.selectedTab?.terminalSession?.id,
                       "Only a newly opened sheet captures the current destination")
    }

    func testWorkspaceClosureRemovesOnlyOwnedSnippets() throws {
        let model = try makeModel()
        let closed = model.selectedWorkspace.id
        let other = try model.store.createWorkspace(title: "Other")
        let global = TerminalSnippet(title: "Global", text: "global")
        let scoped = TerminalSnippet(title: "Scoped", text: "scoped", workspaceID: closed.rawValue)
        let otherScoped = TerminalSnippet(title: "Other", text: "other", workspaceID: other.rawValue)
        for entry in [global, scoped, otherScoped] { XCTAssertTrue(model.terminalSnippetStore.save(entry)) }
        model.deleteWorkspace(closed)
        XCTAssertFalse(model.workspaces.contains { $0.id == closed })
        XCTAssertEqual(model.terminalSnippetStore.snippets, [global, otherScoped])
    }

    func testClosingLastTabCleansOnlyRemovedWorkspaceScope() throws {
        for hasNeighbor in [false, true] {
            let model = try makeModel()
            let closed = model.selectedWorkspace.id
            let closingTab = try XCTUnwrap(model.selectedTab)
            let global = TerminalSnippet(title: "Global", text: "global")
            let scoped = TerminalSnippet(title: "Closed", text: "closed", workspaceID: closed.rawValue)
            var retained = [global]
            if hasNeighbor {
                let otherID = try model.store.createWorkspace(title: "Other")
                retained.append(TerminalSnippet(title: "Other", text: "other", workspaceID: otherID.rawValue))
            }
            for entry in retained + [scoped] { XCTAssertTrue(model.terminalSnippetStore.save(entry)) }
            model.selectWorkspace(closed)
            model.closeTab(closingTab.id)
            XCTAssertFalse(model.workspaces.contains { $0.id == closed },
                           "The closed workspace identity must disappear even when it was the final workspace")
            XCTAssertFalse(model.workspaces.isEmpty, "The store replaces the final workspace with a new identity")
            XCTAssertEqual(model.terminalSnippetStore.snippets, retained)
        }
    }

    func testClosingOneOfSeveralTabsPreservesSurvivingWorkspaceSnippets() throws {
        let model = try makeModel()
        let workspaceID = model.selectedWorkspace.id
        model.createTerminalTab()
        let closingTab = try XCTUnwrap(model.selectedTab)
        let scoped = TerminalSnippet(title: "Kept", text: "kept", workspaceID: workspaceID.rawValue)
        XCTAssertTrue(model.terminalSnippetStore.save(scoped))
        model.closeTab(closingTab.id)
        XCTAssertTrue(model.workspaces.contains { $0.id == workspaceID })
        XCTAssertEqual(model.terminalSnippetStore.snippets, [scoped])
    }
}
