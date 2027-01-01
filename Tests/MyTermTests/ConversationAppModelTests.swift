import Darwin
import MyTermCore
import MyTermPlatform
import MyTermUI
import Observation
import XCTest
@testable import MyTerm

/// What `ConversationAppModelTests` and `ConversationAppModelOfflineTests` share.
@MainActor
class ConversationAppModelTestCase: XCTestCase {
    var directory: URL!
    var server: FakeConversationServer!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        server = FakeConversationServer(directory: directory.appendingPathComponent("server"))
    }

    override func tearDown() async throws {
        server = nil
        UserDefaults.standard.removeObject(forKey: AppModel.artifactsWidthKey)
        UserDefaults.standard.removePersistentDomain(forName: "MyTermTests.\(directory.lastPathComponent)")
        try FileManager.default.removeItem(at: directory)
    }

    func makeModel(isActive: Bool = false,
                   confirmsClose: @escaping @MainActor (ActiveProcessClosePrompt) -> Bool = { _ in true }) throws -> AppModel {
        try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            confirmClosingActiveProcesses: confirmsClose,
            externalWebOpener: { _, _, _ in true },
            conversationServer: server,
            isApplicationActive: { isActive }
        )
    }

    func conversationTabs(_ model: AppModel) -> [MyTermCore.Tab] {
        model.store.selectedWorkspace.allTabs.filter(\.isConversation)
    }
}

@MainActor
final class ConversationAppModelTests: ConversationAppModelTestCase {
    func testSplitAndNewWorkspaceOpenABrowserWhenAsked() throws {
        let model = try makeModel()
        model.updateGlobalSettings {
            $0.newPaneContent = .browser
            $0.newWorkspaceContent = .browser
        }

        model.splitFocusedTerminal(orientation: .horizontal)
        XCTAssertEqual(model.store.selectedWorkspace.selectedTab?.browserSession?.url, AppModel.browserStartPage)
        XCTAssertNil(model.errorDescription)

        model.createWorkspace()
        XCTAssertEqual(model.store.selectedWorkspace.allTabs.map { $0.browserSession != nil }, [true])
        XCTAssertNil(model.errorDescription)
    }

    func testTheClosingWarningSaysWhatStopsAndWhatIsKept() {
        func detail(_ running: [String], _ unverified: [String] = [], processes: [String] = []) -> String {
            ActiveProcessClosePrompt(title: "Close?", confirmButtonTitle: "Close", processNames: processes,
                                     conversationTitles: running, unverifiedConversationTitles: unverified).detail
        }
        XCTAssertEqual(detail(["Fix it"]), """
        This conversation is still working: “Fix it”. Closing stops the agent, anything queued and anything running in the background.

        You can open a closed conversation again and carry on.
        """)
        XCTAssertTrue(detail(["A", "B"]).hasPrefix("These conversations are still working: “A”, “B”. Closing stops the agents,"))
        XCTAssertTrue(detail([], ["C"]).hasPrefix("MyTerm can't tell whether “C” is still working."))
        XCTAssertEqual(detail([], processes: ["vim", "vim", "make"]),
                       "The following processes are still running: make, vim (2). Closing will terminate them.")
    }

    func testAStoredConversationChoiceOpensATerminalWhileTurnedOff() throws {
        let model = try makeModel()
        model.updateGlobalSettings { $0.newPaneContent = .conversation }

        model.splitFocusedTerminal(orientation: .horizontal)

        XCTAssertNotNil(model.store.selectedWorkspace.selectedTab?.terminalSession)
        XCTAssertTrue(conversationTabs(model).isEmpty)
    }

    func testTheSidebarSlotShowsTheMostUrgentOfTerminalAndConversation() {
        func slot(_ attention: AgentActivity?, _ state: ConversationState?) -> AgentActivity? {
            SidebarWorkspaceRowModel(
                id: WorkspaceID(), emoji: nil, title: "Work", isPinned: false, color: nil, folderID: nil,
                isSelected: false, attention: attention, claudeAccount: nil, claudeAccountLabel: nil,
                hasTerminalNotice: false, agentIdentity: nil, showsIdleAgentIcon: false,
                conversationState: state).slotActivity
        }
        let asking = ConversationState(kind: .waiting, waitingFor: .permission)
        XCTAssertEqual(slot(.working, asking), .awaitingInput)
        XCTAssertEqual(slot(nil, ConversationState(kind: .working)), .working)
        XCTAssertEqual(slot(.awaitingInput, ConversationState(kind: .working)), .awaitingInput)
        XCTAssertNil(slot(nil, .idle))
    }

    func testFullAccessWritesAndRemovesTheServersMarker() throws {
        let model = try makeModel()
        let marker = server.files.fullAccess.path
        XCTAssertEqual(server.files.fullAccess.lastPathComponent, "conversations.full-access")
        XCTAssertFalse(model.store.globalSettings.allowsFullConversationAccess)

        model.setAllowsFullConversationAccess(true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))

        try FileManager.default.removeItem(atPath: marker)
        model.startConversationsIfNeeded()
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "rewritten at launch")

        model.setAllowsFullConversationAccess(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))

        try Data().write(to: server.files.fullAccess)
        model.startConversationsIfNeeded()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "a marker nobody asked for goes")
        XCTAssertNil(model.errorDescription)
    }

    func testApprovingEverythingNeedsFullAccessAndIsOffUntilChosen() throws {
        let model = try makeModel()
        let marker = server.files.approveAll.path
        XCTAssertEqual(server.files.approveAll.lastPathComponent, "conversations.approve-all")

        model.setAllowsFullConversationAccess(true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        model.setApprovesAllInFullAccess(true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker))

        model.setAllowsFullConversationAccess(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker), "nothing to approve without it")
        model.setAllowsFullConversationAccess(true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker), "the choice is kept")
        model.setApprovesAllInFullAccess(false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
        XCTAssertNil(model.errorDescription)
    }

    func testOneFolderHasOneSetHoweverItsPathIsWritten() throws {
        let store = ConversationMemoryStore(url: directory.appendingPathComponent("memory/conversation-picks.json"))
        let real = directory.appendingPathComponent("real"), link = directory.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try store.saveChoices(ConversationPicks(agent: .claude, project: real.path, worktree: false), forFolder: link.path + "/")

        XCTAssertEqual(store.choices(forFolder: real.path), ConversationPicks(agent: .claude, worktree: false))
        XCTAssertNil(store.choices(forFolder: directory.path))
    }

    func testAnOlderVersionsFileKeepsItsProjectAndFolders() throws {
        let url = directory.appendingPathComponent("conversation-picks.json")
        let id = WorkspaceID()
        let old = """
        {"\(id.rawValue.uuidString)":{"picks":{"agent":"claude","model":"opus","project":"/tmp/a"},\
        "folders":[{"path":"/tmp/a","lastUsed":0}]}}
        """
        try Data(old.utf8).write(to: url)
        let store = ConversationMemoryStore(url: url)
        XCTAssertNil(store.loadFailure)
        XCTAssertEqual(store.lastProject(for: id), "/tmp/a")
        try store.saveProject("/tmp/b", for: id)

        struct OldEntry: Decodable { struct Folder: Decodable { let path: String }; let picks: ConversationPicks; let folders: [Folder] }
        let entry = try JSONDecoder().decode([String: OldEntry].self, from: Data(contentsOf: url))[id.rawValue.uuidString]
        XCTAssertEqual(entry?.picks, ConversationPicks(project: "/tmp/b"))
        XCTAssertEqual(entry?.folders.map(\.path), ["/tmp/a"])
    }

    func testEditingCodexDefaultsLeavesClaudeTheDefaultAgent() throws {
        let model = try makeModel()
        let workspaceID = model.store.selectedWorkspaceID
        func set(_ value: String, _ field: ConversationDefaultField, at scope: TerminalSettingsScope) {
            model.setSetting(value, at: scope,
                             global: \TerminalPreferences.[conversation: field, agent: .codex],
                             override: \TerminalPreferencesOverrides.[conversation: field, agent: .codex])
        }

        set("gpt-global", .model, at: .global)
        set("low", .reasoning, at: .workspace(workspaceID))

        XCTAssertEqual(model.store.globalSettings.defaultConversationAgent, ConversationAgent.claude)
        XCTAssertEqual(model.store.globalSettings.conversationChoices(for: .codex),
                       ConversationStartingChoices(model: "gpt-global"))
        XCTAssertEqual(model.store.globalSettings.conversationChoices(for: .claude), ConversationStartingChoices())
        let workspace = try XCTUnwrap(model.resolvedSettings(for: .workspace(workspaceID)))
        XCTAssertEqual(workspace.defaultConversationAgent, ConversationAgent.claude)
        XCTAssertEqual(workspace.conversationChoices(for: .codex),
                       ConversationStartingChoices(model: "gpt-global", reasoning: "low"))
        XCTAssertEqual(workspace.conversationChoices(for: .claude), ConversationStartingChoices())
    }

    func testTheCommandBrowserChordBelongsToConversationPanesOnly() {
        let chord = MyTermCommandShortcuts.browseCommands
        XCTAssertEqual(chord, KeyChord(key: "/", modifiers: [.command]))
        // Unclaimed by any other command, and not taken from a web page.
        XCTAssertFalse(MyTermCommandShortcuts.allReserved.contains(chord))
    }

    func testTheDebugFixtureOpensAConversationPane() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Conversation/basic-events.jsonl")
        let model = try makeModel()

        model.openConversationFixtureIfRequested(arguments: ["MyTerm", "--conversation-fixture", fixture.path])

        XCTAssertNil(model.errorDescription)
        XCTAssertEqual(conversationTabs(model).compactMap { $0.conversationSession?.conversationID }, ["conv-1"])
        XCTAssertTrue(model.conversations.usesFixture)
    }
}

final class FakeConversationServer: ConversationServer, @unchecked Sendable {
    let files: ConversationServerFiles
    var answers = true
    /// The transport the next launch gets; an empty script when nil.
    var next: (any ConversationTransport)?

    init(directory: URL) {
        files = ConversationServerFiles(directory: directory)
    }

    func ensureRunning() async throws {}

    func makeTransport() -> any ConversationTransport {
        guard answers else { return SilentTransport() }
        return next ?? ScriptedConversationTransport(events: [])
    }
}

struct SilentTransport: ConversationTransport {
    let isRelayed = false
    var events: AsyncStream<ConversationTransportEvent> { AsyncStream { _ in } }
    func send(_ frame: ConversationFrame) async throws {}
}
