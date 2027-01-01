import XCTest
@testable import MyTermCore

@MainActor
final class ConversationPaneTests: XCTestCase {
    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: directory)
    }

    private func pane(_ id: String? = "conv-1") -> ConversationPaneSession {
        ConversationPaneSession(conversationID: id, agent: .codex, baseFolder: "/tmp/projects",
                                folder: "/tmp/projects/demo", title: "Fast input drops")
    }

    func testGrokConversationSurvivesReloadWithItsIdentity() throws {
        let agent = try JSONDecoder().decode(ConversationAgent.self, from: Data(#""grok""#.utf8))
        XCTAssertEqual(agent, .grok)
        XCTAssertEqual(agent.agentIdentity, .grok)
        let tab = Tab.conversation(ConversationPaneSession(conversationID: "session", agent: agent, baseFolder: "/tmp"))
        XCTAssertEqual(try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(tab)), tab)
    }

    func testConversationTabSurvivesEncodingAndReloading() throws {
        let tab = Tab.conversation(pane())
        XCTAssertEqual(try JSONDecoder().decode(Tab.self, from: JSONEncoder().encode(tab)), tab)

        let url = directory.appendingPathComponent("workspaces.json")
        let store = try WorkspaceStore(persistenceURL: url)
        let workspaceID = store.selectedWorkspaceID
        let groupID = store.selectedWorkspace.focusedTabGroupID
        let tabID = try store.addTab(to: workspaceID, tabGroupID: groupID, content: .conversation(pane(nil)))
        try store.updateConversationSession(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID) {
            $0.conversationID = "conv-9"
        }
        try store.flush()

        let reloaded = try WorkspaceStore(persistenceURL: url)
        XCTAssertEqual(reloaded.selectedWorkspace.tab(id: tabID)?.conversationSession?.conversationID, "conv-9")
    }

    func testDisplayTitleFallsBackUntilTheConversationHasOne() {
        XCTAssertEqual(Tab.conversation(pane()).automaticDisplayTitle, "Fast input drops")
        var untitled = pane(nil)
        untitled.title = nil
        XCTAssertEqual(Tab.conversation(untitled).automaticDisplayTitle, "New conversation")
    }

    func testSettingsFileWithoutConversationKeysLoadsDefaults() throws {
        let settings = try JSONDecoder().decode(TerminalPreferences.self, from: Data("{}".utf8))
        XCTAssertFalse(settings.usesConversations)
        XCTAssertEqual(settings.defaultConversationAgent, .claude)
        XCTAssertEqual(settings.newWorkspaceContent, .terminal)
        XCTAssertEqual(settings.newPaneContent, .terminal)
        XCTAssertEqual(settings.conversationSetupScript, "")
    }

    func testSettingsResolveAtGlobalFolderAndWorkspaceLevels() throws {
        let store = try WorkspaceStore(persistenceURL: directory.appendingPathComponent("workspaces.json"))
        let folderID = try store.createFolder(title: "Projects")
        let filed = try store.createWorkspace(title: "Filed", folderID: folderID)
        let loose = try store.createWorkspace(title: "Loose")
        try store.updateGlobalSettings {
            $0.usesConversations = true
            $0.defaultConversationAgent = .codex
            $0.newWorkspaceContent = .conversation
            $0.newPaneContent = .conversation
        }
        XCTAssertEqual(try store.resolvedSettings(for: loose).defaultConversationAgent, .codex)
        XCTAssertEqual(try store.resolvedSettings(for: filed).newWorkspaceContent, .conversation)

        try store.updateFolderSettings(folderID) {
            $0.defaultConversationAgent = .claude
            $0.newWorkspaceContent = .terminal
            $0.newPaneContent = .terminal
        }
        var resolved = try store.resolvedSettings(for: filed)
        XCTAssertEqual(resolved.defaultConversationAgent, .claude)
        XCTAssertEqual(resolved.newWorkspaceContent, .terminal)
        XCTAssertEqual(resolved.newPaneContent, .terminal)
        XCTAssertTrue(resolved.usesConversations)
        XCTAssertEqual(try store.resolvedSettings(for: loose).newPaneContent, .conversation)

        try store.updateWorkspaceSettings(filed) {
            $0.defaultConversationAgent = .codex
            $0.newWorkspaceContent = .conversation
            $0.newPaneContent = .conversation
        }
        resolved = try store.resolvedSettings(for: filed)
        XCTAssertEqual(resolved.defaultConversationAgent, .codex)
        XCTAssertEqual(resolved.newWorkspaceContent, .conversation)
        XCTAssertEqual(resolved.newPaneContent, .conversation)
    }

    func testBrowserContentResolvesAtGlobalFolderAndWorkspaceLevels() throws {
        let store = try WorkspaceStore(persistenceURL: directory.appendingPathComponent("workspaces.json"))
        let folderID = try store.createFolder(title: "Projects")
        let filed = try store.createWorkspace(title: "Filed", folderID: folderID)
        try store.updateGlobalSettings {
            $0.newWorkspaceContent = .browser
            $0.newPaneContent = .browser
        }
        XCTAssertEqual(try store.resolvedSettings(for: filed).newPaneContent, .browser)
        try store.updateFolderSettings(folderID) { $0.newPaneContent = .terminal }
        XCTAssertEqual(try store.resolvedSettings(for: filed).newPaneContent, .terminal)
        XCTAssertEqual(try store.resolvedSettings(for: filed).newWorkspaceContent, .browser)
        try store.updateWorkspaceSettings(filed) { $0.newPaneContent = .browser }
        XCTAssertEqual(try store.resolvedSettings(for: filed).newPaneContent, .browser)

        let encoded = try JSONEncoder().encode(store.globalSettings)
        XCTAssertEqual(try JSONDecoder().decode(TerminalPreferences.self, from: encoded).newPaneContent, .browser)
    }

    func testEveryContentIsListedAndConversationIsDisabledWhileTurnedOff() {
        let off = NewPaneContent.options(offersConversation: false)
        XCTAssertEqual(off.map(\.content), [.terminal, .browser, .conversation])
        XCTAssertEqual(off.map(\.isEnabled), [true, true, false])
        XCTAssertEqual(NewPaneContent.options(offersConversation: true).map(\.isEnabled), [true, true, true])
    }

    func testCompanionViewLeavesConversationsOutAndRepairsSelection() throws {
        let terminal = Tab.terminal(workingDirectory: nil)
        let conversation = Tab.conversation(pane())
        let mixed = TabGroup(tabs: [terminal, conversation], selectedTabID: conversation.id)
        let only = TabGroup(tabs: [Tab.conversation(pane("conv-2"))])
        var workspace = Workspace(title: "Work", tabs: [terminal])
        workspace.layout = .split(
            id: SplitNodeID(), orientation: .horizontal, children: [.group(mixed), .group(only)], weights: [0.5, 0.5])
        workspace.focusedTabGroupID = only.id

        let view = CompanionWorkspaceView(workspace)
        XCTAssertEqual(view.groups.map(\.id), [mixed.id])
        XCTAssertEqual(view.groups.first?.tabs.map(\.id), [terminal.id])
        XCTAssertEqual(view.groups.first?.selectedTabID, terminal.id)
        XCTAssertEqual(view.focusedGroupID, mixed.id)
        guard case .group = view.layout else { return XCTFail("The emptied split should collapse") }
    }

    func testCompanionPositionsSkipConversationTabs() {
        let group = TabGroup(tabs: [
            Tab.conversation(pane()), Tab.terminal(workingDirectory: nil), Tab.terminal(workingDirectory: nil),
        ])
        XCTAssertEqual(group.index(forCompanionIndex: 0), 1)
        XCTAssertEqual(group.index(forCompanionIndex: 1), 2)
        XCTAssertEqual(group.index(forCompanionIndex: 2), 3)
        // Out of range stays out of range, so the store refuses it, and nothing overflows.
        XCTAssertFalse(group.tabs.indices.contains(group.index(forCompanionIndex: .max)))
        XCTAssertGreaterThan(group.index(forCompanionIndex: 3), group.tabs.count)
        XCTAssertLessThan(group.index(forCompanionIndex: .min), 0)
    }

    func testEveryConversationStateMapsToTheTerminalIndicatorThatReadsTheSame() {
        let task = [ConversationBackgroundTask(id: "b", kind: .command, title: "Tests")]
        let expected: [(ConversationState, AgentActivity?)] = [
            (ConversationState(kind: .working), .working),
            (ConversationState(kind: .waiting, waitingFor: .permission), .awaitingInput),
            (ConversationState(kind: .waiting, waitingFor: .question), .awaitingInput),
            (ConversationState(kind: .waiting, waitingFor: .review), .awaitingInput),
            (ConversationState(kind: .waiting, waitingFor: .message), .finished),
            (ConversationState(kind: .waiting, waitingFor: .message, background: task), .working),
            (ConversationState(kind: .waiting, waitingFor: .question, background: task), .awaitingInput),
            (ConversationState(kind: .waiting, waitingFor: .other("new")), .awaitingInput),
            (ConversationState(kind: .waiting), .awaitingInput),
            (.idle, nil),
            (ConversationState(kind: .other("new")), nil),
        ]
        for (state, activity) in expected {
            XCTAssertEqual(state.agentActivity, activity, "\(state)")
        }
        XCTAssertEqual(ConversationAgent.claude.agentIdentity, .claude)
        XCTAssertEqual(ConversationAgent.codex.agentIdentity, .codex)
        XCTAssertNil(ConversationAgent.scripted.agentIdentity)
        XCTAssertNil(ConversationAgent.other("new").agentIdentity)
    }

    func testServerFilesTurnTheHostOnAndCarryTheSetupScript() throws {
        let files = ConversationServerFiles(directory: directory.appendingPathComponent("server"))
        XCTAssertFalse(files.isEnabled)
        try files.enable()
        XCTAssertTrue(files.isEnabled)
        try files.writeSetupScript(" /usr/local/bin/setup ")
        XCTAssertEqual(try String(contentsOf: files.setupScript, encoding: .utf8), "/usr/local/bin/setup\n")
        XCTAssertEqual(files.setupScript.deletingLastPathComponent().path, files.directory.path)
        XCTAssertEqual(files.setupScript.lastPathComponent, "conversations.setup-script")
        XCTAssertThrowsError(try files.writeSetupScript("setup.sh"))
        try files.writeSetupScript("")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.setupScript.path))
        try files.disable()
        try files.disable()
        XCTAssertFalse(files.isEnabled)
    }

    func testEverySwitchIsKeptInACopyThatOutlivesARestart() throws {
        let restore = directory.appendingPathComponent("profile/restore-state")
        let durable = ConversationServerFiles.durableDirectory(besideRestoreDirectory: restore)
        XCTAssertEqual(durable.path, directory.appendingPathComponent("profile/conversation-switches").path)
        let files = ConversationServerFiles(directory: directory.appendingPathComponent("runtime"),
                                            durableDirectory: durable)
        try files.enable()
        try files.writeSetupScript("/usr/local/bin/setup")
        try files.setFullAccess(true, approvesAll: true)
        let names = ["conversations.enabled", "conversations.setup-script",
                     "conversations.full-access", "conversations.approve-all"]
        for name in names {
            let copy = durable.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: files.directory.appendingPathComponent(name)), name)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int, 0o600, name)
        }
        try files.setFullAccess(false, approvesAll: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: durable.appendingPathComponent("conversations.full-access").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: durable.appendingPathComponent("conversations.approve-all").path))

        try files.forgetDurableEnablement()
        XCTAssertTrue(FileManager.default.fileExists(atPath: durable.appendingPathComponent("conversations.enabled").path),
                      "never chosen is not off, so what joining an account turned on stays on")

        try files.recordTurnedOff(true)
        let off = durable.appendingPathComponent("conversations.disabled")
        XCTAssertEqual(try Data(contentsOf: off), Data())
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: off.path)[.posixPermissions] as? Int, 0o600)
        try files.enable()
        XCTAssertTrue(FileManager.default.fileExists(atPath: off.path), "saved panes needing a host are not a choice")
        try files.forgetDurableEnablement()
        XCTAssertTrue(files.isEnabled, "the running server keeps its own switch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: durable.appendingPathComponent("conversations.enabled").path))

        try files.recordTurnedOff(false)
        try files.recordTurnedOff(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: off.path))
    }

    func testPaletteOffersANewConversationByName() {
        XCTAssertEqual(
            JumpPalette.newConversationRow(for: JumpPaletteQuery(parsing: "new conv"))?.destination, .newConversation)
        XCTAssertNil(JumpPalette.newConversationRow(for: JumpPaletteQuery(parsing: "")))
        XCTAssertNil(JumpPalette.newConversationRow(for: JumpPaletteQuery(parsing: "shell")))
    }
}
