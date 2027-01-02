import MyTermCore
import MyTermRemote
import XCTest
import os
@testable import MyTermCompanion

/// A server that records what it is asked to start and stop.
final class RecordingServer: AccountServing {
    struct State {
        var launched: [AccountLaunchRequest] = []
        var stopped: [UUID] = []
        var stopFails = false
    }

    let state = OSAllocatedUnfairLock(initialState: State())

    func sessions() async throws -> [AccountSession] { [] }

    func launch(_ request: AccountLaunchRequest) async throws -> UUID {
        state.withLock { $0.launched.append(request) }
        return request.sessionID
    }

    func stop(session: UUID) async throws {
        try state.withLock { state in
            if state.stopFails { throw URLError(.networkConnectionLost) }
            state.stopped.append(session)
        }
    }
}

private final class MemorySecrets: SecretStore {
    private let values = OSAllocatedUnfairLock(initialState: [String: Data]())
    func read(account: String) throws -> Data? { values.withLock { $0[account] } }
    func write(_ data: Data, account: String) throws { values.withLock { $0[account] = data } }
    func delete(account: String) throws { _ = values.withLock { $0.removeValue(forKey: account) } }
}

@MainActor
final class AccountTests: XCTestCase {
    private let studio = AccountUITestFixture.servers[0].id
    private let build = AccountUITestFixture.servers[1].id
    private let workspace = AccountUITestFixture.workspaceID
    private let group = TabGroupID(rawValue: AccountUITestFixture.uuid(0x10))

    func testNewMobileWorkspaceExplicitlyMarksBrowserFallback() throws {
        var layout = AccountLayout()
        let workspaceID = AccountUITestFixture.uuid(0x51)
        try layout.addWorkspace(id: workspaceID.uuidString, groupID: AccountUITestFixture.uuid(0x52).uuidString,
                                title: "Phone workspace", folderID: nil)
        XCTAssertTrue(try XCTUnwrap(layout.workspaces.first).mobileBrowserFallback)
        XCTAssertEqual(layout.browserProfileIDForNewMobileTab(workspaceID: workspaceID), workspaceID.uuidString)
    }

    private func makeScene() -> (SceneModel, AccountModel, RecordingServer) {
        let server = RecordingServer()
        let account = AccountUITestFixture.account()
        account.serverOverride = { _ in server }
        return (SceneModel(account: account), account, server)
    }

    private func tabs(_ account: AccountModel) throws -> [AccountLayout.Tab] {
        try XCTUnwrap(account.layout).workspaces.flatMap(\.groups).flatMap(\.tabs)
    }

    private func session(_ json: String) throws -> AccountSession {
        try JSONDecoder().decode(AccountSession.self, from: Data(json.utf8))
    }

    func testOneWorkspaceHoldsTabsFromSeveralServers() throws {
        let layout = AccountUITestFixture.layout(split: true)
        let session = try session(#"""
            {"id":"\#(AccountUITestFixture.uuid(0x40).uuidString)","running":true,"title":"make",
             "directory":"/srv/app","agent":"claude","agentState":"awaitingInput","changedAt":1000}
            """#)
        let projection = AccountProjection.build(layout, sessions: [studio: [session]])

        XCTAssertEqual(Set(layout.workspaces[0].groups.flatMap(\.tabs).map(\.serverID)), [studio, build])
        let tab = try XCTUnwrap(projection.workspaces.first?.groups.first?.tabs.first)
        XCTAssertEqual(tab.title, "make")
        XCTAssertEqual(tab.workingDirectory?.path, "/srv/app")
        XCTAssertEqual(tab.agentActivity, .awaitingInput)
        XCTAssertEqual(tab.isRunning, true)
    }

    func testAFinishedTurnKeepsItsOwnTimeWhenTheScreenRedraws() throws {
        let session = try session(#"""
            {"id":"\#(AccountUITestFixture.uuid(0x40).uuidString)","running":true,"agent":"claude",
             "agentState":"finished","changedAt":9000,"agentSince":1000}
            """#)
        let projection = AccountProjection.build(AccountUITestFixture.layout(split: true), sessions: [studio: [session]])

        let tab = try XCTUnwrap(projection.workspaces.first?.groups.first?.tabs.first)
        XCTAssertEqual(tab.agentActivity, .finished)
        XCTAssertEqual(tab.agentActivityDate, Date(timeIntervalSince1970: 1))
        XCTAssertEqual(tab.agentLastChangeDate, Date(timeIntervalSince1970: 9))
    }

    func testAConversationTabSaysWhatItsConversationIsDoing() throws {
        var layout = AccountUITestFixture.layout(split: false)
        layout.workspaces[0].groups[0].tabs.append(AccountLayout.Tab(
            id: UUID().uuidString, title: "Conversation", kind: .conversation, serverID: studio,
            conversation: .init(id: "c1", agent: "claude", baseFolder: "/srv", folder: "/srv")))
        func tab(_ state: ConversationState, on server: String) throws -> RemoteTabProjection {
            let summary = ConversationSummary(id: "c1", title: "Fix the build", agent: .claude, baseFolder: "/srv",
                                              folder: "/srv", state: state, updatedAt: "2027-01-01T00:00:00Z")
            return try XCTUnwrap(AccountProjection.build(layout, sessions: [:], conversations: [server: ["c1": summary]])
                .workspaces[0].groups[0].tabs.last)
        }

        XCTAssertEqual(try tab(.init(kind: .working), on: studio).agentActivity, .working)
        let asking = try tab(.init(kind: .waiting, waitingFor: .question), on: studio)
        XCTAssertEqual(asking.agentActivity, .awaitingInput)
        XCTAssertEqual(asking.title, "Fix the build")
        XCTAssertEqual(asking.agentActivityDate, try Date("2027-01-01T00:00:00Z", strategy: .iso8601))
        XCTAssertNil(try tab(.init(kind: .working), on: build).agentActivity, "another server's conversation")
    }

    func testANewTerminalStartsOnTheChosenServerAndThenGetsItsTab() async throws {
        let (scene, account, server) = makeScene()

        let id = try await scene.createTab(.terminal, in: group, of: workspace, on: build)

        let request = try XCTUnwrap(server.state.withLock { $0.launched.first })
        let tab = try XCTUnwrap(account.layout?.tab(id.rawValue))
        XCTAssertEqual(tab.serverID, build)
        XCTAssertEqual(tab.sessionID?.accountUUID, request.sessionID)
    }

    func testATerminalThisPhoneStartedCanTypeWithoutAskingForControl() async throws {
        let (scene, account, server) = makeScene()
        try await scene.createTab(.terminal, in: group, of: workspace, on: build)
        let session = try XCTUnwrap(server.state.withLock { $0.launched.first }).sessionID
        let phone = UUID()
        let lease = NativeTerminalWire.Controller(owner: phone, revision: 1, ownerConnected: true)

        XCTAssertTrue(account.claimLaunched(session))
        let launched = TerminalSurfaceState(route: testTerminalRoute())
        launched.expectLaunchControl()
        launched.applyNativeControl(lease, ownClient: phone)
        launched.finishNativeCheckpoint(ownClient: phone)
        XCTAssertTrue(launched.ownsControl)

        // Claimed once: a terminal that was released, or started elsewhere, stays a viewer.
        XCTAssertFalse(account.claimLaunched(session))
        let reopened = TerminalSurfaceState(route: testTerminalRoute())
        reopened.applyNativeControl(lease, ownClient: phone)
        reopened.finishNativeCheckpoint(ownClient: phone)
        XCTAssertFalse(reopened.ownsControl)
        XCTAssertTrue(reopened.holdsLease)
    }

    func testASessionIsStoppedWhenItsTabCannotBeAdded() async throws {
        let (scene, account, server) = makeScene()
        account.editOverride = { _ in throw AccountLayoutEditError.missing }

        do {
            try await scene.createTab(.terminal, in: group, of: workspace, on: build)
            XCTFail("the edit failed")
        } catch {
            XCTAssertEqual(error as? AccountLayoutEditError, .missing)
        }

        let launched = server.state.withLock { $0.launched.map(\.sessionID) }
        XCTAssertEqual(server.state.withLock { $0.stopped }, launched)
    }

    func testASessionThatCannotBeStoppedEitherIsReported() async throws {
        let (scene, account, server) = makeScene()
        account.editOverride = { _ in throw AccountLayoutEditError.missing }
        server.state.withLock { $0.stopFails = true }

        do {
            try await scene.createTab(.terminal, in: group, of: workspace, on: build)
            XCTFail("the edit failed")
        } catch {
            guard case .orphanedSession(let name, _)? = error as? AccountModelError else {
                return XCTFail("\(error)")
            }
            XCTAssertEqual(name, "Build box")
        }
    }

    func testClosingARunningTerminalAsksFirst() async throws {
        let (scene, account, server) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let sessionID = try XCTUnwrap(tab.sessionID)
        account.apply(sessions: [try session(#"{"id":"\#(sessionID)","running":true}"#)], for: tab.serverID)
        let id = TabID(rawValue: tab.id.accountUUID)

        let asked = try await scene.closeTab(id, confirmed: false)
        guard case .needsConfirmation(let running) = asked else { return XCTFail("\(asked)") }
        XCTAssertEqual(running.count, 1)
        XCTAssertNotNil(account.layout?.tab(id.rawValue))
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])

        let closed = try await scene.closeTab(id, confirmed: true)
        XCTAssertEqual(closed, .closed)
        XCTAssertNil(account.layout?.tab(id.rawValue))
        XCTAssertEqual(server.state.withLock { $0.stopped }, [sessionID.accountUUID])
    }

    func testClosingATerminalNotYetHeardAboutAsksFirst() async throws {
        let (scene, account, server) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })

        let asked = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: false)

        guard case .needsConfirmation = asked else { return XCTFail("\(asked)") }
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])
    }

    func testATabAnotherDeviceKeptKeepsItsSession() async throws {
        let (scene, account, server) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let before = try XCTUnwrap(account.layout)
        // The other device's move wins the merge, so saving brings the tab back.
        account.saveOverride = { account.apply(layout: before); return true }

        _ = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: true)

        XCTAssertNotNil(account.layout?.tab(tab.id.accountUUID))
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])
    }

    func testASessionOutlivesAClosedTabUntilTheRemovalIsSaved() async throws {
        let (scene, account, server) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let sessionID = try XCTUnwrap(tab.sessionID)
        account.saveOverride = { false }

        _ = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: true)
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])
        let unsent = await account.sendUnsentChanges()
        XCTAssertTrue(unsent)

        account.saveOverride = { true }
        await account.finishClosing([])
        XCTAssertEqual(server.state.withLock { $0.stopped }, [sessionID.accountUUID])
    }

    func testAnAccountBeingLeftTakesNoChangesUntilThatIsCancelled() async throws {
        let (scene, account, server) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let before = account.layout
        account.holdEdits()

        do {
            _ = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: true)
            XCTFail("The tab was closed")
        } catch { XCTAssertEqual(error as? AccountModelError, .beingLeft) }
        XCTAssertEqual(account.layout, before)
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])

        account.releaseEdits()
        _ = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: true)
        XCTAssertNil(account.layout?.tab(tab.id.accountUUID))
    }

    func testASessionClosedBeforeQuittingIsStoppedAfterTheNextLaunch() async throws {
        let (scene, account, server) = makeScene()
        let file = FileManager.default.temporaryDirectory.appending(path: "stops-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = AccountModel(accountID: account.accountID, relayOrigin: account.relayOrigin,
                                 pendingStopsFile: file)
        first.serverOverride = { _ in server }
        first.apply(layout: try XCTUnwrap(account.layout))
        first.saveOverride = { false }
        scene.account = first
        let tab = try XCTUnwrap(tabs(first).first { $0.kind == .terminal })
        let sessionID = try XCTUnwrap(tab.sessionID)

        _ = try await scene.closeTab(TabID(rawValue: tab.id.accountUUID), confirmed: true)
        XCTAssertEqual(server.state.withLock { $0.stopped }, [])

        let next = AccountModel(accountID: account.accountID, relayOrigin: account.relayOrigin,
                                pendingStopsFile: file)
        next.serverOverride = { _ in server }
        next.apply(layout: try XCTUnwrap(first.layout))
        let stillToDo = await next.sendUnsentChanges()

        XCTAssertFalse(stillToDo)
        XCTAssertEqual(server.state.withLock { $0.stopped }, [sessionID.accountUUID])
    }

    func testAConversationScreenFollowsTheFolderChosenAfterItWasPushed() async throws {
        let (scene, account, _) = makeScene()
        let id = try await scene.createTab(.conversation, in: group, of: workspace, on: build)
        var pushed = try XCTUnwrap(account.conversationRoute(tabID: id.rawValue))
        pushed.baseFolder = ""

        try await account.edit { layout in
            try layout.updateTab(id.rawValue) { $0.conversation?.baseFolder = "/srv/app" }
        }

        XCTAssertEqual(scene.currentConversationRoute(pushed).baseFolder, "/srv/app")
        XCTAssertEqual(scene.currentConversationRoute(pushed).id, pushed.id)
    }

    func testARelativePathOpensFromThePanesCurrentFolder() async throws {
        let (scene, account, _) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let sessionID = try XCTUnwrap(tab.sessionID)
        account.apply(sessions: [try session(#"{"id":"\#(sessionID)","running":true,"directory":"/srv/app"}"#)],
                      for: tab.serverID)
        let route = TerminalRoute(connectionID: testConnection(serverID: tab.serverID),
                                  workspaceID: workspace.rawValue, groupID: group.rawValue,
                                  tabID: tab.id.accountUUID, sessionID: sessionID.accountUUID, title: "Terminal")

        scene.openFileFromTerminal("../notes/a.txt", route: route)

        guard case .serverFile(let request)? = scene.sheet else { return XCTFail("no file sheet") }
        XCTAssertEqual(request.path, "/srv/notes/a.txt")
    }

    func testAConversationTabMovesLikeTheOthers() async throws {
        let (scene, account, _) = makeScene()
        let id = try await scene.createTab(.conversation, in: group, of: workspace, on: build)
        let pane = { try XCTUnwrap(account.layout?.workspaces.first?.groups.first).tabs.map(\.id.accountUUID) }

        await scene.moveTab(id, toIndex: 0)

        XCTAssertEqual(try pane().first, id.rawValue)
        XCTAssertNil(scene.errorMessage)
    }

    func testOnlyAnAgentThatWouldNotComeBackIsExplained() throws {
        XCTAssertNil(AccountModel.agentResumeSentence("ready"))
        let codes = ["launchOptions", "permissionMode", "pluginMissing", "profile", "incomplete", "turnedOff", "noReport"]
        let unknown = try XCTUnwrap(AccountModel.agentResumeSentence("somethingNew"))
        for code in codes {
            XCTAssertNotEqual(AccountModel.agentResumeSentence(code), unknown, code)
        }
        XCTAssertFalse(unknown.contains("somethingNew"))
    }

    func testAnAgentThatCameBackWithoutSomethingSaysWhat() throws {
        let (_, account, _) = makeScene()
        let tab = try XCTUnwrap(tabs(account).first { $0.kind == .terminal })
        let sessionID = try XCTUnwrap(tab.sessionID)
        func note(_ fields: String) throws -> String? {
            account.apply(sessions: [try session(#"{"id":"\#(sessionID)","running":true,"agent":"claude"\#(fields)}"#)],
                          for: tab.serverID)
            return account.agentResumeNote(forTab: tab.id.accountUUID)
        }

        XCTAssertNil(try note(#","agentResume":"ready""#))
        XCTAssertNil(try note(#","agentResume":"ready","agentNotKept":["somethingNew"]"#))
        XCTAssertEqual(try note(#","agentResume":"ready","agentNotKept":["somethingNew","permissionMode"]"#),
                       "This agent came back asking for approvals again.")
        let both = try XCTUnwrap(note(#","agentResume":"turnedOff","agentNotKept":["pluginMissing"]"#))
        XCTAssertTrue(both.hasPrefix(AccountModel.agentLossSentence(.pluginMissing)), both)
        XCTAssertTrue(both.hasSuffix(try XCTUnwrap(AccountModel.agentResumeSentence("turnedOff"))), both)
        XCTAssertEqual(Set(AccountSession.AgentLoss.allCases.map(AccountModel.agentLossSentence)).count, 3)
    }

    func testTheDiagnosticsLogHoldsNoAddressesTokensOrCodes() {
        let secrets = ["https://relay.example.com/enroll?token=abc", "db.internal:5432/admin", "192.168.1.20:8080",
                       "localhost:3000", "c2VjcmV0LWtleS1tYXRlcmlhbDEyMzQ1Njc4",
                       "0f8fad5b-d9cb-469f-a165-70867728950e", "1234 5678", "87654321"]
        for secret in secrets {
            let scrubbed = DiagnosticsLog.scrubbed("failed for \(secret): timed out")
            XCTAssertFalse(scrubbed.contains(secret), "\(secret) -> \(scrubbed)")
            XCTAssertTrue(scrubbed.hasSuffix(": timed out"), scrubbed)
        }
        let plain = "The operation couldn't be completed. (RemoteError error 4.) session=1a2b3c4d"
        XCTAssertEqual(DiagnosticsLog.scrubbed(plain), plain)
    }

    func testASplitAddsAPaneBesideTheGroup() async throws {
        let (scene, account, _) = makeScene()
        let before = try XCTUnwrap(account.layout?.workspaces.first).groups.count

        let id = try await scene.createTab(.browser, in: group, of: workspace, on: build,
                                           url: URL(string: "http://localhost:3000"), splitting: .right)

        let value = try XCTUnwrap(account.layout?.workspaces.first)
        XCTAssertEqual(value.groups.count, before + 1)
        XCTAssertEqual(value.groups.last?.tabs.map { $0.id.accountUUID }, [id.rawValue])
    }

    func testANewWorkspaceStartsWithATerminalOnTheChosenServer() async throws {
        let (scene, account, server) = makeScene()

        let id = try await scene.createWorkspace(on: build)

        let value = try XCTUnwrap(account.layout?.workspaces.first { $0.id.accountUUID == id.rawValue })
        XCTAssertEqual(value.groups.first?.tabs.map(\.serverID), [build])
        XCTAssertEqual(server.state.withLock { $0.launched.count }, 1)
    }

    func testATypedAddressIsKeptOnTheSharedTab() async throws {
        let (scene, account, _) = makeScene()
        let id = try await scene.createTab(.browser, in: group, of: workspace, on: build,
                                           url: URL(string: "https://example.com"))
        let route = BrowserRoute(connectionID: testConnection(serverID: build), workspaceID: workspace.rawValue,
                                 groupID: group.rawValue, tabID: id.rawValue, title: "Browser", url: nil)

        await scene.saveBrowserAddress(route, try XCTUnwrap(URL(string: "http://localhost:8080")))

        XCTAssertEqual(account.layout?.tab(id.rawValue)?.url, "http://localhost:8080")
    }

    func testAConversationLinkOpensFromItsOwnServer() async throws {
        let (scene, account, _) = makeScene()
        var route = ConversationRoute(serverID: build, conversationID: "c", baseFolder: "/srv")

        await scene.openFromConversation(URL(fileURLWithPath: "/srv/report.pdf"), route: route)
        guard case .serverFile(let request)? = scene.sheet else { return XCTFail("no file sheet") }
        XCTAssertEqual(request.serverID, build)
        XCTAssertEqual(request.path, "/srv/report.pdf")

        route.workspaceID = workspace.rawValue
        route.groupID = group.rawValue
        await scene.openFromConversation(try XCTUnwrap(URL(string: "http://localhost:4000/x")), route: route)
        XCTAssertTrue(try tabs(account).contains { $0.serverID == build && $0.url == "http://localhost:4000/x" })
    }

    func testAPastedImageIsUploadedAndItsPathTyped() async throws {
        XCTAssertEqual(try TerminalImagePath.typed("/tmp/a b.png"), "/tmp/a\\ b.png")
        XCTAssertThrowsError(try TerminalImagePath.typed("/tmp/a\nrm.png"))
        XCTAssertThrowsError(try TerminalImagePath.typed("relative.png"))
    }

    func testANewConversationStartsInTheFolderOfOneBesideIt() async throws {
        let (scene, account, _) = makeScene()
        let first = try await scene.createTab(.conversation, in: group, of: workspace, on: build)
        var layout = try XCTUnwrap(account.layout)
        for workspaceIndex in layout.workspaces.indices {
            for groupIndex in layout.workspaces[workspaceIndex].groups.indices {
                for tabIndex in layout.workspaces[workspaceIndex].groups[groupIndex].tabs.indices
                where layout.workspaces[workspaceIndex].groups[groupIndex].tabs[tabIndex].id == first.rawValue.uuidString {
                    layout.workspaces[workspaceIndex].groups[groupIndex].tabs[tabIndex].conversation?.folder = "/srv/chosen"
                }
            }
        }
        account.apply(layout: layout)

        XCTAssertEqual(scene.workingDirectory(in: group, of: workspace, on: build), "/srv/chosen")
    }

    func testAServerOnlyAddressClickedInATerminalOpensFromThatServer() async throws {
        let (scene, account, _) = makeScene()
        // `nas.office.test` is a LAN name; `example.com` is on the internet.
        let resolve: RemoteNameResolver = { host in
            [host == "nas.office.test" ? Data([192, 168, 1, 9]) : Data([93, 184, 216, 34])]
        }
        for link in ["http://localhost:3000/", "http://192.168.1.20/", "https://nas.office.test/"] {
            let url = try XCTUnwrap(URL(string: link))
            let inTerminal = await TerminalLinks.isOnServer(url, resolve: resolve)
            XCTAssertTrue(inTerminal, link)
            let inConversation = await CompanionConversationServer.Opening.placed(url, isReachable: true,
                                                                                 resolve: resolve)
            XCTAssertEqual(inConversation, .serverPage, link)
        }
        for link in ["https://example.com/", "mailto:someone@example.com"] {
            let onServer = await TerminalLinks.isOnServer(try XCTUnwrap(URL(string: link)), resolve: resolve)
            XCTAssertFalse(onServer, link)
        }
        let open = await CompanionConversationServer.Opening.placed(
            try XCTUnwrap(URL(string: "https://example.com/")), isReachable: true, resolve: resolve)
        XCTAssertEqual(open, .web)
        let route = TerminalRoute(connectionID: testConnection(serverID: build), workspaceID: workspace.rawValue,
                                  groupID: group.rawValue, tabID: UUID(), sessionID: UUID(), title: "Terminal")

        await scene.openFromTerminal(try XCTUnwrap(URL(string: "http://localhost:3000/")), route: route)

        let opened = try XCTUnwrap(tabs(account).first { $0.url == "http://localhost:3000/" })
        XCTAssertEqual(opened.serverID, build)
        XCTAssertEqual(opened.kind, .browser)
    }

    func testOnlyAFileOnTheServerIsReadFromATerminalLink() {
        XCTAssertEqual(TerminalLinks.serverPath("/var/log/a.txt"), "/var/log/a.txt")
        XCTAssertEqual(TerminalLinks.serverPath("file:///var/log/a.txt"), "/var/log/a.txt")
        XCTAssertNil(TerminalLinks.serverPath("https://example.com/a"))
        XCTAssertEqual(TerminalLinks.serverPath("relative/a.txt"), "relative/a.txt")
    }

    func testTheServerIsOnlyAskedForWhenThereIsAChoice() {
        XCTAssertEqual(NewTabRequest.automaticServer(among: [AccountUITestFixture.servers[0]]), studio)
        XCTAssertNil(NewTabRequest.automaticServer(among: AccountUITestFixture.servers))
        XCTAssertNil(NewTabRequest.automaticServer(among: []))
    }

    func testAnUnreachableServerAndAnOldOneReadDifferently() {
        let (scene, account, _) = makeScene()
        XCTAssertNil(scene.serverProblem(build))
        account.apply(state: .offline("timeout"), for: build)
        XCTAssertEqual(scene.serverProblem(build), "Can't reach Build box right now, retrying")
        XCTAssertNil(scene.serverProblem(studio), "the other server keeps working")
        account.apply(state: .needsUpdate, for: build)
        XCTAssertEqual(scene.serverProblem(build), "Build box needs an update")
    }

    func testAnOlderLayoutKeyNeverReplacesANewerOne() throws {
        let store = LayoutKeyStore(secrets: MemorySecrets(), accountID: UUID())
        let newer = try AccountLayoutKey(generation: 2, key: Data(repeating: 2, count: AccountLayoutKey.keyBytes))
        let older = try AccountLayoutKey(generation: 1, key: Data(repeating: 1, count: AccountLayoutKey.keyBytes))
        XCTAssertNil(try store.load())
        try store.save(newer)
        try store.save(older)
        XCTAssertEqual(try store.load(), newer)
    }

    func testOldPairingRecordsAreFoundAndDeleted() throws {
        let secrets = MemorySecrets()
        let records = LegacyPairingRecords(secrets: secrets)
        XCTAssertFalse(try records.exist())
        for key in LegacyPairingRecords.storageKeys { try secrets.write(Data("x".utf8), account: key) }
        XCTAssertTrue(try records.exist())
        try records.delete()
        XCTAssertFalse(try records.exist())
        for key in LegacyPairingRecords.storageKeys { XCTAssertNil(try secrets.read(account: key)) }
    }

    func testAServerFileIsReadInPiecesAndRefusedWhenItChanges() async throws {
        let piece = AccountServerClient.maximumReadLength
        let contents = Data((0..<(piece * 2 + 5)).map { UInt8(truncatingIfNeeded: $0) })
        let destination = FileManager.default.temporaryDirectory.appending(path: "download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destination) }
        let size = Int64(contents.count)
        func parts(_ chunks: [(Int64, Int64, Data)]) -> AsyncThrowingStream<AccountFileChunk, Error> {
            AsyncThrowingStream { continuation in
                for (size, offset, data) in chunks {
                    continuation.yield(AccountFileChunk(size: size, offset: offset, data: data))
                }
                continuation.finish()
            }
        }

        try await ServerFileDownload.run(to: destination, parts: parts([
            (size, 0, contents.subdata(in: 0..<piece)),
            (size, Int64(piece), contents.subdata(in: piece..<piece * 2)),
            (size, Int64(piece * 2), contents.subdata(in: piece * 2..<contents.count)),
        ]))
        XCTAssertEqual(try Data(contentsOf: destination), contents)

        do {
            try await ServerFileDownload.run(to: destination, parts: parts([
                (size, 0, contents.prefix(piece)), (size + 1, Int64(piece), contents.prefix(piece)),
            ]))
            XCTFail("the size changed")
        } catch { XCTAssertEqual(error as? ServerFileDownload.Failure, .changed) }

        do {
            try await ServerFileDownload.run(to: destination,
                                             parts: parts([(ServerFileDownload.maximumBytes + 1, 0, Data())]))
            XCTFail("too large")
        } catch {
            XCTAssertEqual(error as? ServerFileDownload.Failure,
                           .tooLarge(ServerFileDownload.maximumBytes + 1))
        }
    }

    func testRenameAndSignInInput() {
        XCTAssertFalse(RenameRule.accepts("  "))
        XCTAssertTrue(RenameRule.accepts("Logs"))
        XCTAssertFalse(RenameRule.accepts(String(repeating: "a", count: RenameRule.maximumBytes + 1)))
        XCTAssertNil(SignInRelayChoice(hosted: "", custom: "  ").origin)
        XCTAssertEqual(SignInRelayChoice(hosted: "", custom: " https://relay.example.test ").origin,
                       "https://relay.example.test")
    }
}
