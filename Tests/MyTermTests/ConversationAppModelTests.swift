import Darwin
import MyTermCore
import MyTermPlatform
import MyTermUI
import Observation
import XCTest
@testable import MyTerm

@MainActor
final class ConversationAppModelTests: XCTestCase {
    private var directory: URL!
    private var server: FakeConversationServer!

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

    private func makeModel(isActive: Bool = false) throws -> AppModel {
        try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            externalWebOpener: { _, _, _ in true },
            conversationServer: server,
            isApplicationActive: { isActive }
        )
    }

    private func conversationTabs(_ model: AppModel) -> [MyTermCore.Tab] {
        model.store.selectedWorkspace.allTabs.filter(\.isConversation)
    }

    func testTurningConversationsOnWaitsForTheHost() async throws {
        let model = try makeModel()
        XCTAssertFalse(model.offersConversations)

        await model.setUsesConversations(true)

        XCTAssertTrue(model.offersConversations)
        XCTAssertTrue(server.files.isEnabled)
        XCTAssertNil(model.errorDescription)
    }

    func testASilentHostLeavesTheSettingOff() async throws {
        server.answers = false
        let model = try makeModel()
        model.conversations.connectTimeout = .milliseconds(200)

        await model.setUsesConversations(true)

        XCTAssertFalse(model.offersConversations)
        // Silence alone does not say the server is old.
        XCTAssertFalse(model.conversations.serverNeedsUpdate)
        XCTAssertFalse(server.files.isEnabled)
        XCTAssertNotNil(model.errorDescription)
    }

    func testARestartRewritesTheMarkerAndSetupScriptForSavedConversations() async throws {
        let first = try makeModel()
        await first.setUsesConversations(true)
        first.setConversationSetupScript("/usr/local/bin/setup")
        first.createConversationTab()
        await first.setUsesConversations(false)
        try first.store.flush()
        try FileManager.default.removeItem(at: server.files.directory)

        let second = try makeModel()
        await second.conversationStartup?.value

        XCTAssertTrue(server.files.isEnabled)
        XCTAssertEqual(try String(contentsOf: server.files.setupScript, encoding: .utf8), "/usr/local/bin/setup\n")
    }

    func testSplitAndNewWorkspaceFollowTheirSettings() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)

        model.splitFocusedTerminal(orientation: .horizontal)
        XCTAssertTrue(conversationTabs(model).isEmpty)

        model.updateGlobalSettings {
            $0.newPaneContent = .conversation
            $0.newWorkspaceContent = .conversation
            $0.defaultConversationAgent = .codex
        }
        model.splitFocusedTerminal(orientation: .vertical)
        XCTAssertEqual(model.store.selectedWorkspace.selectedTab?.conversationSession?.agent, .codex)

        model.createWorkspace()
        XCTAssertEqual(model.store.selectedWorkspace.allTabs.count, 1)
        XCTAssertEqual(conversationTabs(model).count, 1)
    }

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

    func testAStoredConversationChoiceOpensATerminalWhileTurnedOff() throws {
        let model = try makeModel()
        model.updateGlobalSettings { $0.newPaneContent = .conversation }

        model.splitFocusedTerminal(orientation: .horizontal)

        XCTAssertNotNil(model.store.selectedWorkspace.selectedTab?.terminalSession)
        XCTAssertTrue(conversationTabs(model).isEmpty)
    }

    func testTurningTheSettingOffKeepsExistingConversationsUsable() async throws {
        let transport = try fixtureTransport()
        server.next = transport
        let model = try makeModel()
        await model.setUsesConversations(true)
        let session = try XCTUnwrap(model.conversations.session)
        let summary = try await XCTUnwrapAsync(try await session.list().first)
        model.openExistingConversation(summary)
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let pane = try XCTUnwrap(tab.conversationSession)
        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)
        await viewModel.activate()
        try await waitUntil { viewModel.isLive }
        try await transport.append(.promptRequested(ConversationPrompt(
            prompt: "prompt-1", turn: "turn-1", kind: .permission, title: "Run the tests", options: [], blocking: true)))

        // A second message the server has accepted and is holding behind the prompt.
        viewModel.draft = "and then commit"
        await viewModel.send()
        try await transport.append(.messageDelivery(message: "scripted-1", delivery: .queued))
        func queued() -> [ConversationMessageEntry] {
            viewModel.entries.compactMap {
                if case .userMessage(let entry) = $0, entry.text == "and then commit" { entry } else { nil }
            }
        }
        try await waitUntil { queued().map(\.delivery) == [.queued] }

        await model.setUsesConversations(false)
        model.createConversationTab()

        XCTAssertFalse(model.offersConversations)
        XCTAssertEqual(conversationTabs(model).map(\.id), [tab.id])
        XCTAssertTrue(model.conversations.session === session)
        XCTAssertTrue(viewModel === model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID))
        try await session.answer("prompt-1", in: summary.id, decision: .permission(.allow))
        try await transport.append(.messageDelivery(message: "scripted-1", delivery: .delivered))
        try await waitUntil { queued().map(\.delivery) == [.delivered] }
        let kinds = await transport.received.map(\.kind)
        XCTAssertTrue(kinds.contains(ConversationRequestKind.answer.rawValue))
        XCTAssertEqual(kinds.filter { $0 == ConversationRequestKind.send.rawValue }.count, 1)
    }

    func testTurningTheSettingOffKeepsTheServersConversationHost() async throws {
        server.next = try fixtureTransport()
        let model = try makeModel()
        await model.setUsesConversations(true)
        await model.setUsesConversations(false)
        try model.store.flush()

        XCTAssertTrue(server.files.isEnabled)

        // A restart of the Mac empties the server's runtime folder.
        try FileManager.default.removeItem(at: server.files.directory)
        server.next = try fixtureTransport()
        let relaunched = try makeModel()
        await relaunched.conversationStartup?.value

        XCTAssertTrue(server.files.isEnabled)
        XCTAssertFalse(relaunched.offersConversations)
    }

    func testAConversationStartedWhileTheMacWasClosedIsFoundAtLaunch() async throws {
        // An empty server when the setting is turned off.
        let model = try makeModel()
        await model.setUsesConversations(true)
        await model.setUsesConversations(false)
        try model.store.flush()

        // Then a paired device starts one, and the Mac restarts.
        try FileManager.default.removeItem(at: server.files.directory)
        server.next = try fixtureTransport()
        let relaunched = try makeModel()
        await relaunched.conversationStartup?.value

        XCTAssertTrue(server.files.isEnabled)
    }

    func testAServerThatAnswersLateClearsNothingItShouldNot() async throws {
        server.next = LateTransport(try fixtureTransport(), delay: .milliseconds(400))
        let model = try makeModel()
        model.conversations.connectTimeout = .milliseconds(50)
        // A saved pane keeps the session alive once the wait gives up.
        _ = try model.store.addTab(
            to: model.store.selectedWorkspaceID,
            tabGroupID: model.store.selectedWorkspace.focusedTabGroupID,
            content: .conversation(ConversationPaneSession(baseFolder: "/tmp")))

        await model.setUsesConversations(true)
        try await waitUntil { if case .ready = model.conversations.session?.connection { true } else { false } }

        XCTAssertFalse(model.conversations.serverNeedsUpdate)
    }

    func testASavedPaneThatWasNeverShownStillOpensTheAgentsPage() async throws {
        server.next = try fixtureTransport()
        let first = try makeModel()
        await first.setUsesConversations(true)
        let summary = try await XCTUnwrapAsync(try await first.conversations.session?.list().first)
        first.openExistingConversation(summary)
        try first.store.flush()

        let transport = try fixtureTransport()
        server.next = transport
        let model = try makeModel()
        await model.conversationStartup?.value
        try await waitUntil { model.conversations.session?.liveConversations.contains(summary.id) == true }
        // The first catch-up is history; give the watcher its turn to note it.
        try await Task.sleep(for: .milliseconds(100))
        try await transport.append(.openRequested(ConversationOpenRequest(
            open: "open-late", url: "https://example.com/late")))

        try await waitUntil {
            model.store.selectedWorkspace.allTabs.contains {
                $0.browserSession?.url.absoluteString == "https://example.com/late"
            }
        }
    }

    func testAnAutomaticPageLeavesTheNeighbouringPanesSelectionAlone() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let conversationGroup = model.store.selectedWorkspace.focusedTabGroupID
        let conversation = try XCTUnwrap(conversationTabs(model).first)
        model.splitFocusedTerminal(orientation: .horizontal)
        let neighbour = model.store.selectedWorkspace.focusedTabGroupID
        let terminalID = try XCTUnwrap(model.store.selectedWorkspace.group(id: neighbour)?.selectedTabID)
        let url = try XCTUnwrap(URL(string: "https://example.com/report"))

        for _ in 0..<2 {
            model.openFromConversation(url, fromAgent: true, workspaceID: model.store.selectedWorkspaceID,
                                       tabID: conversation.id, paneID: conversation.paneID)
        }

        let group = try XCTUnwrap(model.store.selectedWorkspace.group(id: neighbour))
        XCTAssertNotEqual(neighbour, conversationGroup)
        XCTAssertEqual(group.selectedTabID, terminalID)
        XCTAssertEqual(group.tabs.filter { $0.browserSession != nil }.count, 1)
    }

    func testConversationPagesUseTheirOwnProjectsBrowserData() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.updateGlobalSettings { $0.browserDataScope = .projectDirectory }
        let workspaceID = model.store.selectedWorkspaceID
        let groupID = model.store.selectedWorkspace.focusedTabGroupID
        var profiles: [BrowserDataProfile?] = []
        for name in ["one", "two"] {
            let folder = directory.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let tabID = try model.store.addTab(to: workspaceID, tabGroupID: groupID, content: .conversation(
                ConversationPaneSession(baseFolder: directory.path, folder: folder.path)))
            let tab = try XCTUnwrap(model.store.selectedWorkspace.tab(id: tabID))
            let url = try XCTUnwrap(URL(string: "https://example.com/\(name)"))
            model.openFromConversation(url, fromAgent: name == "one", workspaceID: workspaceID,
                                       tabID: tabID, paneID: tab.paneID)
            profiles.append(model.store.selectedWorkspace.allTabs
                .first { $0.browserSession?.url == url }?.browserSession?.profile)
        }

        XCTAssertNotNil(profiles[0])
        XCTAssertNotEqual(profiles[0], profiles[1])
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

    func testFocusReadsAFinishedConversationUntilItFinishesAgain() async throws {
        let (model, transport, viewModel, tab) = try await openedConversation()
        let workspaceID = model.store.selectedWorkspaceID
        model.createTerminalTab()
        try await transport.append(.stateChanged(ConversationState(kind: .working)))
        try await waitUntil { model.conversationState(for: tab)?.agentActivity == .working }

        try await transport.append(.stateChanged(ConversationState(kind: .waiting, waitingFor: .message)))
        try await waitUntil { model.conversationState(for: tab)?.agentActivity == .finished }
        XCTAssertEqual(model.conversationState(forWorkspace: workspaceID)?.agentActivity, AgentActivity.finished)

        model.selectTab(tab.id, in: try XCTUnwrap(model.store.selectedWorkspace.focusedTabGroup).id)

        XCTAssertNil(model.conversationState(for: tab))
        XCTAssertNil(model.conversationState(forWorkspace: workspaceID))
        XCTAssertTrue(viewModel.isLive)

        model.createTerminalTab()
        try await transport.append(.stateChanged(ConversationState(kind: .working)))
        try await waitUntil { model.conversationState(for: tab)?.agentActivity == .working }
        try await transport.append(.stateChanged(ConversationState(kind: .waiting, waitingFor: .message)))
        try await waitUntil { model.conversationState(for: tab)?.agentActivity == .finished }
        XCTAssertEqual(model.conversationState(forWorkspace: workspaceID)?.agentActivity, AgentActivity.finished)
    }

    func testFocusLeavesAQuestionUntilItIsAnswered() async throws {
        let (model, transport, _, tab) = try await openedConversation()
        let workspaceID = model.store.selectedWorkspaceID
        model.createTerminalTab()

        for waitingFor in [ConversationWaitingFor.permission, .question, .review] {
            try await transport.append(.stateChanged(ConversationState(kind: .waiting, waitingFor: waitingFor)))
            try await waitUntil { model.conversationState(for: tab)?.waitingFor == waitingFor }

            model.selectTab(tab.id, in: try XCTUnwrap(model.store.selectedWorkspace.focusedTabGroup).id)
            model.markVisibleTabsAsRead()

            XCTAssertEqual(model.conversationState(for: tab)?.agentActivity, AgentActivity.awaitingInput)
            XCTAssertEqual(model.conversationState(forWorkspace: workspaceID)?.agentActivity, AgentActivity.awaitingInput)
        }
    }

    func testANewConversationStartsWithTheWorkspacesSettings() async throws {
        server.next = try fixtureTransport()
        let model = try makeModel()
        await model.setUsesConversations(true)
        let workspaceID = model.store.selectedWorkspaceID
        model.setSetting("plan", at: .global,
                         global: \TerminalPreferences.[conversation: .permissions, agent: .claude],
                         override: \TerminalPreferencesOverrides.[conversation: .permissions, agent: .claude])
        model.createConversationTab()
        let pane = try XCTUnwrap(conversationTabs(model).first?.conversationSession)
        let viewModel = model.conversationViewModel(for: pane, workspaceID: workspaceID)

        XCTAssertEqual(viewModel.currentPermissions, ConversationPermissions.plan)

        model.setSetting("skip", at: .workspace(workspaceID),
                         global: \TerminalPreferences.[conversation: .permissions, agent: .claude],
                         override: \TerminalPreferencesOverrides.[conversation: .permissions, agent: .claude])

        XCTAssertEqual(viewModel.currentPermissions, ConversationPermissions.skip)
    }

    func testASettingsDefaultReachesTheCreateRequest() async throws {
        let create = try await createRequest(setupScript: "")

        XCTAssertEqual(create.model, "script-2")
        XCTAssertEqual(create.permissions, ConversationPermissions.plan)
    }

    func testTheSetupScriptsDefaultBeatsTheSetting() async throws {
        let create = try await createRequest(setupScript: "/tmp/setup.sh")

        XCTAssertEqual(create.model, "script-1")
        XCTAssertEqual(create.permissions, ConversationPermissions.ask)
    }

    /// Sends a first message with settings that differ from what the scripted server offers.
    private func createRequest(setupScript: String) async throws -> ConversationRequest.Create {
        let transport = try fixtureTransport()
        server.next = transport
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.setConversationSetupScript(setupScript)
        model.updateGlobalSettings {
            $0.defaultConversationAgent = .scripted
            $0[conversation: .model, agent: .scripted] = "script-2"
            $0[conversation: .permissions, agent: .scripted] = "plan"
        }
        model.createConversationTab()
        let pane = try XCTUnwrap(conversationTabs(model).first?.conversationSession)
        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)
        await viewModel.activate()
        viewModel.draft = "hello"
        try await waitUntil { viewModel.canSend }
        await viewModel.send()
        let requests = await transport.requests(of: .create)
        let frame = try XCTUnwrap(requests.first)
        return try JSONDecoder().decode(ConversationRequest.Create.self, from: frame.payload)
    }

    func testTheConversationsFolderSplitsATerminalWhateverANewPaneOpensWith() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.updateGlobalSettings { $0.newPaneContent = .browser }
        model.createConversationTab()
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let pane = try XCTUnwrap(tab.conversationSession)

        model.splitConversationPane(pane.paneID, withTerminalAt: directory.path)

        let group = try XCTUnwrap(model.store.selectedWorkspace.focusedTabGroup)
        XCTAssertEqual(group.selectedTab.terminalSession?.workingDirectory?.standardizedFileURL.path,
                       directory.standardizedFileURL.path)
        XCTAssertEqual(model.store.selectedWorkspace.orderedGroups.count, 2)

        model.splitConversationPane(pane.paneID, withTerminalAt: directory.path + "/gone")

        XCTAssertEqual(model.store.selectedWorkspace.orderedGroups.count, 2)
        XCTAssertNotNil(model.errorDescription)
    }

    func testTheSetupScriptIsStoredWithoutTheFieldLosingFocus() async throws {
        let model = try makeModel()
        let draft = SetupScriptDraft(pause: .milliseconds(20))
        draft.attach(to: model)
        var stored: String { model.store.globalSettings.conversationSetupScript }

        draft.text = "/tmp/pasted.sh"
        XCTAssertEqual(stored, "/tmp/pasted.sh")

        draft.text = "/tmp/pasted.sh2"
        XCTAssertEqual(stored, "/tmp/pasted.sh")
        try await waitUntil { stored == "/tmp/pasted.sh2" }

        // Half typed: nothing is stored and nothing is reported.
        draft.text = ""
        draft.text = "s"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(stored, "")
        XCTAssertNil(model.errorDescription)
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

    func testASettingsChangeAsksForTheChoicesAgain() async throws {
        let (model, transport, _, _) = try await openedConversation()
        func asked() async -> Int { await transport.requests(of: .options).count }
        func waitForMore(than count: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while await asked() <= count {
                guard ContinuousClock.now < deadline else { return XCTFail("No new options request") }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        var before = await asked()
        model.setAllowsFullConversationAccess(true)
        try await waitForMore(than: before)

        before = await asked()
        model.setConversationSetupScript("/tmp/setup.sh")
        try await waitForMore(than: before)

        before = await asked()
        await model.setUsesConversations(false)
        try await waitForMore(than: before)
    }

    func testAConversationsFilesAndLinksAreRoutedAsATerminalsAre() async throws {
        let engine = CapturingTerminalEngine()
        var commands: [String] = []
        var defaultApp: [String] = []
        var webApps: [String] = []
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: engine,
            startsTerminalProcesses: true,
            browserLauncherURL: nil,
            textFileOpenCommandRunner: { command, _, _, completion in
                commands.append("\(command.script) <\(command.path)>")
                completion(0)
            },
            externalFileOpener: { defaultApp.append($0.lastPathComponent); return true },
            externalWebOpener: { url, _, _ in webApps.append(url.absoluteString); return true },
            conversationServer: server
        )
        await model.setUsesConversations(true)
        model.updateGlobalSettings {
            $0.textFileOpenCommand = "editor {file}"
            $0.webLinkDestination = .myterm
            $0.webLinkRules = [WebLinkRule(
                domain: "external.example", destination: .application(bundleIdentifier: "com.apple.Safari"))]
        }
        model.createConversationTab()
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let pane = try XCTUnwrap(tab.conversationSession)
        var revealed: [String] = []
        model.conversationFiles = ConversationFileOpener(
            reveal: { revealed.append($0.lastPathComponent) }, wantsReveal: { false },
            composeMail: { _ in XCTFail("No mail here") })
        let folder = URL(fileURLWithPath: pane.folder, isDirectory: true).resolvingSymlinksInPath()
        let files = directory.appendingPathComponent("files").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func file(_ name: String, mode: Int = 0o600) throws -> URL {
            let url = files.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url
        }
        var pages: [URL] {
            model.store.selectedWorkspace.allTabs.compactMap { $0.browserSession?.url }
        }
        func click(_ url: URL) {
            model.openFromConversation(
                url, fromAgent: false, workspaceID: model.store.selectedWorkspaceID,
                tabID: tab.id, paneID: pane.paneID)
        }
        let plan = try file("plan.md")
        let page = try file("index.html")
        let image = try file("file-types.png")

        model.openConversationFile(plan.path, paneID: pane.paneID)
        model.openConversationFile(page.path, paneID: pane.paneID)
        model.openConversationFile(image.path, paneID: pane.paneID)

        XCTAssertEqual(commands, [#"exec editor "${1}" <"# + "\(plan.path)>"])
        XCTAssertEqual(pages.map(\.lastPathComponent), ["index.html"])
        XCTAssertEqual(defaultApp, ["file-types.png"])

        click(try XCTUnwrap(URL(string: "https://external.example/issues/1")))
        click(try XCTUnwrap(URL(string: "https://inside.example/pull/2")))

        XCTAssertEqual(webApps, ["https://external.example/issues/1"])
        XCTAssertEqual(pages.last?.host, "inside.example")

        // The same inputs from a terminal reach the same three places.
        model.createTerminalTab()
        let terminal = try XCTUnwrap(engine.sessions.last)
        terminal.onEvent?(.openURL(plan))
        terminal.onEvent?(.openURL(image))
        terminal.onEvent?(.openURL(page))
        terminal.onEvent?(.openURL(try XCTUnwrap(URL(string: "https://external.example/issues/1"))))

        XCTAssertEqual(commands, Array(repeating: #"exec editor "${1}" <"# + "\(plan.path)>", count: 2))
        XCTAssertEqual(defaultApp, ["file-types.png", "file-types.png"])
        XCTAssertEqual(pages.filter { $0.lastPathComponent == "index.html" }.count, 2)
        XCTAssertEqual(webApps.count, 2)

        // A relative path starts at the conversation's working folder.
        let relative = folder.appendingPathComponent("relative-\(UUID().uuidString).md")
        try Data("x".utf8).write(to: relative)
        defer { try? FileManager.default.removeItem(at: relative) }
        model.openConversationFile(relative.lastPathComponent, paneID: pane.paneID)
        click(try XCTUnwrap(URL(string: relative.lastPathComponent)))

        XCTAssertEqual(commands.suffix(2), Array(repeating: #"exec editor "${1}" <"# + "\(relative.path)>", count: 2)[...])
        XCTAssertTrue(revealed.isEmpty)
        XCTAssertNil(model.errorDescription)

        // What would run by being opened is only shown.
        let link = files.appendingPathComponent("innocent.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try file("run.command"))
        for url in [try file("setup.pkg"), try file("build", mode: 0o700), link] {
            model.openConversationFile(url.path, paneID: pane.paneID)
        }

        XCTAssertEqual(revealed, ["setup.pkg", "build", "run.command"])
        XCTAssertEqual(defaultApp.count, 2)

        model.openConversationFile(files.path + "/gone.txt", paneID: pane.paneID)
        XCTAssertNotNil(model.errorDescription)
    }

    func testAConversationsLinkOfAnotherSchemeIsOnlyOfferedForCopying() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let pane = try XCTUnwrap(tab.conversationSession)
        var mailed: [URL] = []
        model.conversationFiles = ConversationFileOpener(
            reveal: { _ in }, wantsReveal: { false }, composeMail: { mailed.append($0) })
        func click(_ text: String) throws {
            model.refusedConversationLink = nil
            model.openFromConversation(
                try XCTUnwrap(URL(string: text)), fromAgent: false,
                workspaceID: model.store.selectedWorkspaceID, tabID: tab.id, paneID: pane.paneID)
        }

        for link in ["some-app://run?do=it", "ssh://host.example", "tel:12345", "x-apple.systempreferences:x"] {
            try click(link)
            XCTAssertEqual(model.refusedConversationLink?.absoluteString, link)
        }
        // Through the pane's own click path, which must let other schemes reach the host.
        model.refusedConversationLink = nil
        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)
        viewModel.open("ssh://host.example", fromAgent: false)
        XCTAssertEqual(model.refusedConversationLink?.absoluteString, "ssh://host.example")

        try click("mailto:someone@example.com")
        XCTAssertNil(model.refusedConversationLink)
        XCTAssertEqual(mailed.map(\.absoluteString), ["mailto:someone@example.com"])
    }

    // MARK: What a project remembers

    /// A model whose settings and scripted server both differ from what the tests pick.
    private func rememberingModel(_ transport: ScriptedConversationTransport,
                                  setupScript: String = "/tmp/setup.sh") async throws -> AppModel {
        server.next = transport
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.setConversationSetupScript(setupScript)
        model.updateGlobalSettings { $0.defaultConversationAgent = .scripted }
        return model
    }

    /// A new conversation tab on `folder`.
    private func newConversation(in model: AppModel, on folder: String) async throws -> ConversationViewModel {
        model.createConversationTab()
        let pane = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.conversationSession)
        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)
        await viewModel.activate()
        await viewModel.showProjectPicker()
        await viewModel.choose(.folder(path: folder, name: "", isRepository: true, branch: nil))
        await viewModel.closeProjectPicker()?.value
        return viewModel
    }

    private func start(_ viewModel: ConversationViewModel, on transport: ScriptedConversationTransport)
        async throws -> ConversationRequest.Create {
        viewModel.draft = "hello"
        try await waitUntil { viewModel.canSend }
        await viewModel.send()
        XCTAssertNil(viewModel.actionError)
        let frame = try await XCTUnwrapAsync(await transport.requests(of: .create).last)
        return try JSONDecoder().decode(ConversationRequest.Create.self, from: frame.payload)
    }

    func testEachProjectStartsWithWhatWasLastUsedThereAfterARelaunch() async throws {
        let app = directory.appendingPathComponent("app").path, money = directory.appendingPathComponent("money").path
        let transport = try fixtureTransport()
        let first = try await rememberingModel(transport)

        var viewModel = try await newConversation(in: first, on: app)
        viewModel.setWorktree(true)
        _ = try await start(viewModel, on: transport)

        viewModel = try await newConversation(in: first, on: money)
        await viewModel.choose(.model, "script-2")
        viewModel.setWorktree(false)
        _ = try await start(viewModel, on: transport)

        // The latest use of a project replaces the one before it, in every field.
        viewModel = try await newConversation(in: first, on: app)
        await viewModel.choose(.profile, "auto")
        await viewModel.choose(.model, "script-2")
        await viewModel.choose(.reasoning, "low")
        await viewModel.choose(.permissions, "plan")
        viewModel.setWorktree(false)
        _ = try await start(viewModel, on: transport)
        try first.store.flush()

        let again = try fixtureTransport()
        let second = try await rememberingModel(again)
        second.updateGlobalSettings {
            $0.defaultConversationAgent = .codex
            $0[conversation: .permissions, agent: .scripted] = "plan"
        }
        let inApp = try await start(try await newConversation(in: second, on: app), on: again)
        XCTAssertEqual(inApp.agent, .scripted)
        XCTAssertEqual(inApp.folder, app)
        XCTAssertEqual(inApp.profile, "auto")
        XCTAssertEqual(inApp.model, "script-2")
        XCTAssertEqual(inApp.reasoning, "low")
        XCTAssertEqual(inApp.permissions, .plan)
        XCTAssertNotEqual(inApp.worktree, true)

        // The folder's set, not the workspace's.
        second.createWorkspace()
        let inMoney = try await start(try await newConversation(in: second, on: money), on: again)
        XCTAssertEqual(inMoney.model, "script-2")
        XCTAssertEqual(inMoney.reasoning, "high", "used as it stood")
        XCTAssertEqual(inMoney.permissions, .ask)
    }

    func testWhatWasLeftAsItStoodIsRememberedButPermissionsFollowSettings() async throws {
        let off = directory.appendingPathComponent("off").path, on = directory.appendingPathComponent("on").path
        let transport = try fixtureTransport()
        let first = try await rememberingModel(transport, setupScript: "")
        let left = try await start(try await newConversation(in: first, on: off), on: transport)
        XCTAssertEqual(left.model, "script-1")
        let ticked = try await newConversation(in: first, on: on)
        await ticked.choose(.model, "script-2")
        ticked.setWorktree(true)
        _ = try await start(ticked, on: transport)
        try first.store.flush()

        // Without a setup script these settings win wherever nothing is remembered.
        let again = try fixtureTransport()
        let second = try await rememberingModel(again, setupScript: "")
        second.updateGlobalSettings {
            $0[conversation: .model, agent: .scripted] = "script-2"
            $0[conversation: .permissions, agent: .scripted] = "plan"
        }
        let inOff = try await start(try await newConversation(in: second, on: off), on: again)
        XCTAssertEqual(inOff.model, "script-1")
        XCTAssertEqual(inOff.worktree, false)
        XCTAssertEqual(inOff.permissions, .plan)

        second.updateGlobalSettings { $0[conversation: .model, agent: .scripted] = "script-1" }
        let inOn = try await start(try await newConversation(in: second, on: on), on: again)
        XCTAssertEqual(inOn.model, "script-2")
        XCTAssertEqual(inOn.worktree, true)
    }

    func testOnlyChangingTheProjectMovesTheWorkspacesLastProject() async throws {
        let model = try await rememberingModel(try fixtureTransport())
        let earlier = try await newConversation(in: model, on: "/tmp/projects/a")
        _ = try await newConversation(in: model, on: "/tmp/projects/b")
        await earlier.choose(.model, "script-2")
        XCTAssertEqual(model.conversations.memory.lastProject(for: model.store.selectedWorkspaceID), "/tmp/projects/b")
    }

    func testANewTabOpensOnTheLastProjectWithItsAgent() async throws {
        let transport = try fixtureTransport()
        let model = try await rememberingModel(transport)
        let viewModel = try await newConversation(in: model, on: "/tmp/projects/app")
        viewModel.setWorktree(true)
        _ = try await start(viewModel, on: transport)
        model.updateGlobalSettings { $0.defaultConversationAgent = .codex }

        model.createConversationTab()
        let pane = try XCTUnwrap(model.store.selectedWorkspace.selectedTab?.conversationSession)
        XCTAssertEqual(pane.agent, .scripted)
        let opened = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)
        XCTAssertEqual(opened.picks, ConversationPicks(
            agent: .scripted, profile: "auto", model: "script-1", reasoning: "high",
            project: "/tmp/projects/app", worktree: true))
    }

    func testAnUnusedPickIsNotRememberedAndARelaunchedTabMatchesItsProject() async throws {
        let first = try await rememberingModel(try fixtureTransport())
        let viewModel = try await newConversation(in: first, on: "/tmp/projects/app")
        await viewModel.choose(.agent, "codex")
        XCTAssertNil(first.conversations.memory.choices(forFolder: "/tmp/projects/app"))
        try first.store.flush()

        let second = try await rememberingModel(try fixtureTransport())
        let pane = try XCTUnwrap(conversationTabs(second).first?.conversationSession)
        XCTAssertEqual(pane.agent, .codex)
        let restored = second.conversationViewModel(for: pane, workspaceID: second.store.selectedWorkspaceID)
        XCTAssertEqual(restored.picks, ConversationPicks(agent: .scripted, project: "/tmp/projects/app"))
        try await waitUntil { self.conversationTabs(second).first?.conversationSession?.agent == .scripted }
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

    func testSettingsAsksForEveryProfileAndListsTheAnswer() async throws {
        let transport = try fixtureTransport()
        server.next = transport
        let model = try makeModel()
        await model.setUsesConversations(true)
        let workspaceID = model.store.selectedWorkspaceID

        for scope in [TerminalSettingsScope.global, .workspace(workspaceID)] {
            let options = try await model.conversationOptions(for: .claude, scope: scope)

            let requests = await transport.requests(of: .options)
            let frame = try XCTUnwrap(requests.last)
            let request = try JSONDecoder().decode(ConversationRequest.Options.self, from: frame.payload)
            XCTAssertEqual(request.allProfiles, true)
            XCTAssertEqual(options.profiles.map(\.id), ["auto"])
        }
    }

    func testTheCommandBrowserChordBelongsToConversationPanesOnly() {
        let chord = MyTermCommandShortcuts.browseCommands
        XCTAssertEqual(chord, KeyChord(key: "/", modifiers: [.command]))
        // Unclaimed by any other command, and not taken from a web page.
        XCTAssertFalse(MyTermCommandShortcuts.allReserved.contains(chord))
    }

    func testBrowsingCommandsOpensTheFocusedConversationsBrowser() async throws {
        let (model, _, viewModel, tab) = try await openedConversation()
        model.createTerminalTab()

        XCTAssertFalse(model.canBrowseConversationCommands)
        model.browseConversationCommands()
        XCTAssertFalse(viewModel.isShowingCatalogueBrowser)

        model.selectTab(tab.id, in: try XCTUnwrap(model.store.selectedWorkspace.focusedTabGroup).id)

        XCTAssertTrue(model.canBrowseConversationCommands)
        model.browseConversationCommands()
        XCTAssertTrue(viewModel.isShowingCatalogueBrowser)
    }

    func testTheSharedSkillTriggerIsOffPersistedAndReachesOpenPanes() async throws {
        let (model, _, viewModel, _) = try await openedConversation()
        XCTAssertFalse(model.store.globalSettings.unifiesSkillTrigger)
        XCTAssertFalse(viewModel.unifiedSkillTrigger)

        model.setUnifiesSkillTrigger(true)

        XCTAssertTrue(viewModel.unifiedSkillTrigger)
        let saved = try JSONDecoder().decode(
            TerminalPreferences.self, from: JSONEncoder().encode(model.store.globalSettings))
        XCTAssertTrue(saved.unifiesSkillTrigger)

        model.setUnifiesSkillTrigger(false)

        XCTAssertFalse(viewModel.unifiedSkillTrigger)
    }

    func testTheBrowseMenuNoticesAPaneMakingItsViewModel() async throws {
        server.next = try fixtureTransport()
        let model = try makeModel(isActive: true)
        await model.setUsesConversations(true)
        let session = try XCTUnwrap(model.conversations.session)
        let summary = try await XCTUnwrapAsync(try await session.list().first)
        model.openExistingConversation(summary)
        let pane = try XCTUnwrap(conversationTabs(model).first?.conversationSession)
        let changed = expectation(description: "The menu is asked again")
        withObservationTracking {
            XCTAssertFalse(model.canBrowseConversationCommands)
        } onChange: {
            changed.fulfill()
        }

        let viewModel = model.conversationViewModel(for: pane, workspaceID: model.store.selectedWorkspaceID)

        await fulfillment(of: [changed], timeout: 5)
        await viewModel.activate()
        try await waitUntil { model.canBrowseConversationCommands }
    }

    func testBrowsingIsNotOfferedWhileTheComposerIsDisabled() async throws {
        let (model, transport, viewModel, _) = try await openedConversation()
        try await waitUntil { model.canBrowseConversationCommands }

        await transport.disconnect()
        try await waitUntil { viewModel.composerDisabledReason != nil }

        XCTAssertFalse(model.canBrowseConversationCommands)
        model.browseConversationCommands()
        XCTAssertFalse(viewModel.isShowingCatalogueBrowser)
    }

    func testAnAgentsExecutableNeverReachesTheDefaultApplication() async throws {
        var defaultApp: [URL] = []
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            textFileOpenCommandRunner: { _, _, _, _ in XCTFail("No opener may be given these") },
            textFileOpenCommandAvailabilityChecker: { _ in false },
            externalFileOpener: { defaultApp.append($0); return true },
            conversationServer: server
        )
        await model.setUsesConversations(true)
        model.createConversationTab()
        let pane = try XCTUnwrap(conversationTabs(model).first?.conversationSession)
        var revealed: [String] = []
        model.conversationFiles = ConversationFileOpener(
            reveal: { revealed.append($0.lastPathComponent) }, wantsReveal: { false }, composeMail: { _ in })
        let script = directory.appendingPathComponent("run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let command = directory.appendingPathComponent("run.command")
        try Data("#!/bin/sh\n".utf8).write(to: command)

        // No editor command, the default one with nothing to run it, and one that would launch.
        for template in ["", TerminalPreferences.defaultTextFileOpenCommand, "/usr/bin/open {file}"] {
            model.updateGlobalSettings {
                $0.nativeTextFilePatterns = ["*.sh", "*.command"]
                $0.textFileOpenCommand = template
            }
            model.openConversationFile(script.path, paneID: pane.paneID)
            model.openConversationFile(command.path, paneID: pane.paneID)
        }

        XCTAssertEqual(revealed, Array(repeating: ["run.sh", "run.command"], count: 3).flatMap { $0 })
        XCTAssertTrue(defaultApp.isEmpty)
    }

    func testALinkToAnotherComputersFileIsRefused() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let pane = try XCTUnwrap(tab.conversationSession)
        var revealed: [String] = []
        model.conversationFiles = ConversationFileOpener(
            reveal: { revealed.append($0.lastPathComponent) }, wantsReveal: { true }, composeMail: { _ in })
        let file = directory.appendingPathComponent("x.md")
        try Data("x".utf8).write(to: file)
        func click(_ host: String) throws {
            model.openFromConversation(
                try XCTUnwrap(URL(string: "file://\(host)\(file.path)")), fromAgent: false,
                workspaceID: model.store.selectedWorkspaceID, tabID: tab.id, paneID: pane.paneID)
        }

        try click("other-machine")

        XCTAssertTrue(revealed.isEmpty)
        XCTAssertNotNil(model.errorDescription)

        try click("")
        try click("localhost")

        XCTAssertEqual(revealed, ["x.md", "x.md"])
    }

    /// Runs the real opener: the name reaches the program as one argument, however it is quoted.
    func testAFilesNameIsNeverReadByTheShell() async throws {
        let folder = directory.appendingPathComponent("names")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent("out")
        let name = "-it's $(touch ran) `touch ran`; touch ran \"q\"\n$HOME.md"
        let path = folder.appendingPathComponent(name).path
        let placeholders = [
            "{file}", "'{file}'", "\"{file}\"", "",
            // Inside a command substitution the quoting starts over.
            "\"$(printf %s '{file}')\"", "\"$(printf %s \"{file}\")\"", "\"$(printf %s {file})\"",
            "\"`printf %s '{file}'`\"", "\"$( (printf %s '{file}') )\"",
        ]
        for placeholder in placeholders {
            let finished = expectation(description: placeholder)
            let template = "/usr/bin/printf %s \(placeholder) > '\(output.path)'"
            try AppModel.runTextFileOpenCommand(
                TextFileOpenCommand(script: AppModel.textFileOpenScript(template), path: path),
                environment: ProcessInfo.processInfo.environment,
                currentDirectory: folder
            ) { status in
                XCTAssertEqual(status, 0, placeholder)
                finished.fulfill()
            }
            await fulfillment(of: [finished], timeout: 20)

            XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), path, placeholder)
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("ran").path))
        }
    }

    func testBrowsingIsNotOfferedByAServerWithoutTheCatalogue() async throws {
        let transport = try fixtureTransport()
        await transport.setFeatures([])
        server.next = transport
        let model = try makeModel(isActive: true)
        await model.setUsesConversations(true)
        let session = try XCTUnwrap(model.conversations.session)
        let summary = try await XCTUnwrapAsync(try await session.list().first)

        model.openExistingConversation(summary)

        XCTAssertFalse(model.canBrowseConversationCommands)
    }

    func testTheReadingWidthSettingAndArtifactsWidthReachPanes() async throws {
        let (model, _, viewModel, _) = try await openedConversation()
        XCTAssertFalse(viewModel.usesReadingWidth)

        model.setUsesConversationReadingWidth(true)
        viewModel.artifactsWidth = 512

        XCTAssertTrue(viewModel.usesReadingWidth)
        XCTAssertEqual(UserDefaults.standard.double(forKey: AppModel.artifactsWidthKey), 512)
        XCTAssertFalse(model.canFindInSelectedTab, "There is no panel to search")
        viewModel.isShowingArtifacts = true
        XCTAssertTrue(model.canFindInSelectedTab)
    }

    func testClosingAPaneEndsItsHeldMessagesSend() async throws {
        let (model, transport, viewModel, tab) = try await openedConversation()
        await transport.setCatalogue(ConversationCatalogue(agent: .scripted, state: .loading))
        model.setUnifiesSkillTrigger(true)
        viewModel.draft = "/ping"
        var ended = false
        let sending = Task {
            await viewModel.send()
            ended = true
        }
        try await waitUntil { viewModel.heldMessage == "/ping" }

        model.closeTab(tab.id)

        try await waitUntil { ended }
        await sending.value
        XCTAssertFalse(viewModel.isSending)
        XCTAssertEqual(viewModel.draft, "/ping")
        let sent = await transport.requests(of: .send)
        XCTAssertTrue(sent.isEmpty)
    }

    private func openedConversation() async throws
        -> (AppModel, ScriptedConversationTransport, ConversationViewModel, MyTermCore.Tab) {
        let transport = try fixtureTransport()
        server.next = transport
        let model = try makeModel(isActive: true)
        await model.setUsesConversations(true)
        let session = try XCTUnwrap(model.conversations.session)
        let summary = try await XCTUnwrapAsync(try await session.list().first)
        model.openExistingConversation(summary)
        let tab = try XCTUnwrap(conversationTabs(model).first)
        let viewModel = model.conversationViewModel(
            for: try XCTUnwrap(tab.conversationSession), workspaceID: model.store.selectedWorkspaceID)
        await viewModel.activate()
        try await waitUntil { viewModel.isLive }
        return (model, transport, viewModel, tab)
    }

    private func fixtureTransport() throws -> ScriptedConversationTransport {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Conversation/basic-events.jsonl")
        return try ScriptedConversationTransport(jsonl: Data(contentsOf: fixture))
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                return XCTFail("Timed out", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func XCTUnwrapAsync<Value>(_ value: Value?) async throws -> Value {
        try XCTUnwrap(value)
    }

    func testCompanionsNeverSeeConversationTabs() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()

        let sent = model.companionWorkspaceProjection().workspaces.flatMap(\.groups).flatMap(\.tabs)
        let local = model.companionWorkspaceProjection(includingConversations: true)
            .workspaces.flatMap(\.groups).flatMap(\.tabs)

        XCTAssertEqual(sent.map(\.kind), [.terminal])
        XCTAssertFalse(sent.contains { $0.isConversation })
        XCTAssertEqual(local.filter { $0.isConversation }.count, 1)

        let capable = try JSONDecoder().decode(
            RemoteWorkspaceProjection.self,
            from: model.companionProjectionModel(supportsConversations: true) { _ in true }.model)
        XCTAssertEqual(capable.workspaces.flatMap(\.groups).flatMap(\.tabs).map(\.kind), [.terminal, .conversation])
    }

    func testAPageTheAgentAsksForOpensBesideWithoutTakingFocus() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let workspaceID = model.store.selectedWorkspaceID
        let groupID = model.store.selectedWorkspace.focusedTabGroupID
        let tab = try XCTUnwrap(conversationTabs(model).first)

        model.openFromConversation(
            try XCTUnwrap(URL(string: "https://example.com/report")), fromAgent: true,
            workspaceID: workspaceID, tabID: tab.id, paneID: tab.paneID)

        let workspace = model.store.selectedWorkspace
        let beside = try XCTUnwrap(workspace.adjacentTabGroupID(to: groupID, direction: .right))
        XCTAssertEqual(workspace.group(id: beside)?.tabs.compactMap { $0.browserSession?.url.absoluteString },
                       ["https://example.com/report"])
        XCTAssertEqual(workspace.focusedTabGroupID, groupID)
        XCTAssertEqual(workspace.group(id: groupID)?.selectedTabID, tab.id)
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

    func testSelectingAConversationPaneMovesTheFocusToItsGroup() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let workspaceID = model.store.selectedWorkspaceID
        let groupID = model.store.selectedWorkspace.focusedTabGroupID
        let tab = try XCTUnwrap(conversationTabs(model).first)
        model.splitFocusedTerminal(orientation: .horizontal)
        XCTAssertNotEqual(model.store.selectedWorkspace.focusedTabGroupID, groupID)

        ConversationPaneView(
            model: model, workspaceID: workspaceID, tabGroupID: groupID, tab: tab,
            pane: try XCTUnwrap(tab.conversationSession), isFocused: false
        ).select()

        XCTAssertEqual(model.store.selectedWorkspace.focusedTabGroupID, groupID)
    }

    func testClosingAConversationTabDropsItsViewModel() async throws {
        let model = try makeModel()
        await model.setUsesConversations(true)
        model.createConversationTab()
        let tab = try XCTUnwrap(conversationTabs(model).first)
        _ = model.conversationViewModel(
            for: try XCTUnwrap(tab.conversationSession), workspaceID: model.store.selectedWorkspaceID)

        model.closeTab(tab.id)

        XCTAssertNil(model.conversations.model(for: tab.paneID))
    }
}

private final class FakeConversationServer: ConversationServer, @unchecked Sendable {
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

private struct SilentTransport: ConversationTransport {
    let isRelayed = false
    var events: AsyncStream<ConversationTransportEvent> { AsyncStream { _ in } }
    func send(_ frame: ConversationFrame) async throws {}
}

/// A host that takes a while to answer, as one running login-shell probes does.
private struct LateTransport: ConversationTransport {
    let isRelayed = false
    let events: AsyncStream<ConversationTransportEvent>
    private let inner: ScriptedConversationTransport

    init(_ inner: ScriptedConversationTransport, delay: Duration) {
        self.inner = inner
        let source = inner.events
        events = AsyncStream { continuation in
            Task {
                try? await Task.sleep(for: delay)
                for await event in source { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    func send(_ frame: ConversationFrame) async throws { try await inner.send(frame) }
}
