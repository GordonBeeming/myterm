import Foundation
import MyTermCore
import MyTermRemote
import MyTermUI
import XCTest
@testable import MyTerm

@MainActor
final class CompanionConversationAttachTests: XCTestCase {
    private var directory: URL!
    private var control: FakeConversationHostControl!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        control = FakeConversationHostControl()
    }

    override func tearDown() async throws {
        control.release()
        try FileManager.default.removeItem(at: directory)
    }

    private func makeModel(conversations isOn: Bool = true) async throws -> AppModel {
        let control = self.control!
        let model = try AppModel(
            channel: .development,
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            externalWebOpener: { _, _, _ in true },
            conversationServer: FakeHostServer(directory: directory.appendingPathComponent("server")) {
                FakeConversationHost(control)
            },
            isApplicationActive: { false }
        )
        if isOn { await model.setUsesConversations(true) }
        model.conversations.lookupTimeout = .seconds(2)
        return model
    }

    private var workspaceID: (AppModel) -> WorkspaceID { { $0.store.selectedWorkspaceID } }

    private func group(_ model: AppModel) -> TabGroupID {
        model.store.selectedWorkspace.focusedTabGroupID
    }

    private func conversationTabs(_ model: AppModel) -> [MyTermCore.Tab] {
        model.store.selectedWorkspace.allTabs.filter(\.isConversation)
    }

    private func blankTab(_ model: AppModel) throws -> TabID {
        try model.createCompanionTab(
            workspaceID: workspaceID(model), groupID: group(model),
            payload: RemoteTabCreatePayload(kind: .conversation))
    }

    private func attach(_ model: AppModel, tab: TabID?, id: String, replacing: String? = nil,
                        group target: TabGroupID? = nil,
                        isCurrent: () -> Bool = { true }) async throws -> RemoteConversationAttachResult {
        try await model.attachCompanionConversation(
            workspaceID: workspaceID(model), groupID: target ?? group(model), tabID: tab,
            payload: RemoteConversationAttachPayload(conversationID: id, replacing: replacing),
            isCurrent: isCurrent)
    }

    private func pane(_ model: AppModel, _ tab: TabID) -> ConversationPaneSession? {
        model.store.selectedWorkspace.tab(id: tab)?.conversationSession
    }

    func testOnlyACapableCompanionIsSentConversationTabs() async throws {
        let model = try await makeModel()
        let tab = try blankTab(model)

        let capable = try model.companionProjectionModel(supportsConversations: true) { _ in true }
        let full = try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: capable.model)
        XCTAssertTrue(capable.includesConversations)
        XCTAssertEqual(full.offersConversations, true)
        let projected = try XCTUnwrap(full.workspaces.flatMap(\.groups).flatMap(\.tabs).first { $0.id == tab })
        XCTAssertEqual(projected.kind, .conversation)
        XCTAssertNil(projected.conversation?.conversationID)
        XCTAssertNotNil(projected.conversation?.baseFolder)

        let legacy = try model.companionProjectionModel(supportsConversations: false) { _ in true }
        let filtered = try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: legacy.model)
        XCTAssertFalse(legacy.includesConversations)
        XCTAssertNil(filtered.offersConversations)
        XCTAssertNil(filtered.conversationsOmitted)
        XCTAssertFalse(filtered.workspaces.flatMap(\.groups).flatMap(\.tabs).contains(where: \.isConversation))
    }

    func testAProjectionTooBigToSendKeepsTheTerminalsAndSaysSo() async throws {
        let model = try await makeModel()
        _ = try blankTab(model)

        let sent = try model.companionProjectionModel(supportsConversations: true) { _ in false }
        let projection = try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: sent.model)

        XCTAssertFalse(sent.includesConversations)
        XCTAssertEqual(projection.conversationsOmitted, true)
        XCTAssertEqual(projection.offersConversations, false, "A new one could not be shown either")
        XCTAssertEqual(projection.workspaces.flatMap(\.groups).flatMap(\.tabs).map(\.kind), [.terminal])
    }

    func testOfferingFollowsTheSetting() async throws {
        let model = try await makeModel()
        await model.setUsesConversations(false)

        let sent = try model.companionProjectionModel(supportsConversations: true) { _ in true }
        XCTAssertEqual(try JSONDecoder().decode(RemoteWorkspaceProjection.self, from: sent.model)
            .offersConversations, false)
    }

    func testCreatingAConversationTabNeedsTheCapabilityAndTheSetting() async throws {
        let model = try await makeModel()
        let metadata = MessageMetadata(
            requestID: UUID(), hostID: UUID(), runtimeID: UUID(),
            workspaceID: workspaceID(model).rawValue, groupID: group(model).rawValue)
        let command = CommandParameters(
            operation: .tabCreate,
            payload: try JSONEncoder().encode(RemoteTabCreatePayload(kind: .conversation)))

        XCTAssertThrowsError(try model.performCompanionCommand(metadata: metadata, command: command)) {
            XCTAssertEqual($0 as? CompanionCommandError, .unsupportedOperation)
        }
        _ = try model.performCompanionCommand(
            metadata: metadata, command: command, peerSupportsConversations: true)
        XCTAssertEqual(conversationTabs(model).count, 1)

        await model.setUsesConversations(false)
        XCTAssertThrowsError(try model.performCompanionCommand(
            metadata: metadata, command: command, peerSupportsConversations: true)) {
            XCTAssertEqual($0 as? CompanionCommandError, .conversationsUnavailable)
        }
        XCTAssertEqual(conversationTabs(model).count, 1)
    }

    func testReorderPositionsAreReadAgainstTheListThePeerSaw() async throws {
        let model = try await makeModel()
        let terminal = try XCTUnwrap(model.store.selectedWorkspace.allTabs.first?.id)
        _ = try blankTab(model)
        let browser = try model.createCompanionTab(
            workspaceID: workspaceID(model), groupID: group(model),
            payload: RemoteTabCreatePayload(kind: .browser))
        func move(sees: Bool) throws -> [TabID] {
            _ = try model.performCompanionCommand(
                metadata: MessageMetadata(
                    requestID: UUID(), hostID: UUID(), runtimeID: UUID(),
                    workspaceID: workspaceID(model).rawValue, groupID: group(model).rawValue,
                    tabID: browser.rawValue),
                command: CommandParameters(
                    operation: .tabReorder, payload: try JSONEncoder().encode(RemoteTabIndexPayload(index: 1))),
                peerSeesConversations: sees)
            return model.store.selectedWorkspace.allTabs.map(\.id)
        }

        XCTAssertEqual(try move(sees: false).firstIndex(of: browser), 2)
        XCTAssertEqual(try move(sees: true).firstIndex(of: browser), 1)
        XCTAssertEqual(try move(sees: true).first, terminal)
    }

    func testAConversationIsNotCountedAsAPageThatCouldNotBeSearched() async throws {
        let model = try await makeModel()
        _ = try blankTab(model)

        let pages = await model.jumpPalettePageSources()

        XCTAssertEqual(pages.skippedCount, 0)
    }

    func testAttachingBindsTheUnboundTabAndARepeatChangesNothing() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        let tab = try blankTab(model)

        let first = try await attach(model, tab: tab, id: "one")
        let second = try await attach(model, tab: nil, id: "one")

        XCTAssertEqual(first.tabID, tab)
        XCTAssertEqual(second, first)
        XCTAssertEqual(pane(model, tab)?.conversationID, "one")
        XCTAssertEqual(pane(model, tab)?.title, "Title one")
        XCTAssertEqual(pane(model, tab)?.agent, .codex)
        XCTAssertEqual(pane(model, tab)?.folder, "/tmp/project")
        XCTAssertEqual(conversationTabs(model).count, 1)
    }

    func testAConversationTheListLeftOutIsReadFromItsTranscript() async throws {
        control.transcript = fakeSummary("old")
        let model = try await makeModel()

        let result = try await attach(model, tab: try blankTab(model), id: "old")

        XCTAssertEqual(pane(model, result.tabID)?.title, "Title old")
    }

    func testOnlyTheHostsOwnNotFoundIsUnknown() async throws {
        let model = try await makeModel()

        do {
            _ = try await attach(model, tab: try blankTab(model), id: "missing")
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error as? CompanionCommandError, .wrongTarget)
        }
        XCTAssertNil(conversationTabs(model).first?.conversationSession?.conversationID)
    }

    func testAHostThatDoesNotAnswerIsAnErrorToRetry() async throws {
        let model = try await makeModel()
        model.conversations.lookupTimeout = .milliseconds(200)
        control.isSilent = true

        do {
            _ = try await attach(model, tab: nil, id: "one")
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertTrue(error is CompanionConversationAttachError, "\(error)")
        }
        XCTAssertTrue(conversationTabs(model).isEmpty)
    }

    func testAReconnectWithTheFirstLookupPendingLeavesOneTab() async throws {
        control.listed = [fakeSummary("one")]
        control.hold()
        let model = try await makeModel()
        var oldConnectionIsCurrent = true
        let stale = Task { try await self.attach(model, tab: nil, id: "one") { oldConnectionIsCurrent } }
        try await waitUntil { self.control.frames.contains { $0.kind == ConversationRequestKind.list.rawValue } }
        oldConnectionIsCurrent = false
        stale.cancel()
        control.release()
        do {
            _ = try await stale.value
            XCTFail("A lookup from before the reconnect must change nothing")
        } catch {}

        _ = try await attach(model, tab: nil, id: "one")

        XCTAssertEqual(conversationTabs(model).count, 1)
    }

    func testABoundTabIsLeftAloneAndAGonePaneFallsBack() async throws {
        control.listed = [fakeSummary("one"), fakeSummary("two"), fakeSummary("three")]
        let model = try await makeModel()
        let tab = try blankTab(model)
        _ = try await attach(model, tab: tab, id: "one")

        let bound = try await attach(model, tab: tab, id: "two")
        let gone = try await attach(model, tab: TabID(), id: "three", group: TabGroupID())

        XCTAssertNotEqual(bound.tabID, tab)
        XCTAssertEqual(pane(model, tab)?.conversationID, "one")
        XCTAssertEqual(gone.groupID, group(model))
        XCTAssertEqual(conversationTabs(model).count, 3)
    }

    func testAReplacedConversationRebindsItsTab() async throws {
        control.listed = [fakeSummary("first"), fakeSummary("second")]
        let model = try await makeModel()
        let tab = try blankTab(model)
        _ = try await attach(model, tab: tab, id: "first")

        let result = try await attach(model, tab: tab, id: "second", replacing: "first")

        XCTAssertEqual(result.tabID, tab)
        XCTAssertEqual(pane(model, tab)?.conversationID, "second")
        XCTAssertEqual(conversationTabs(model).count, 1)
    }

    func testATabMovedToAnotherPaneIsStillTheOneBound() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        let origin = group(model)
        let tab = try blankTab(model)
        let moved = try XCTUnwrap(model.store.moveTabToNewGroup(
            workspaceID: workspaceID(model), sourceTabGroupID: origin, tabID: tab, beside: origin, edge: .right))

        let result = try await attach(model, tab: tab, id: "one", group: origin)

        XCTAssertEqual(result.tabID, tab)
        XCTAssertEqual(result.groupID, moved)
        XCTAssertEqual(conversationTabs(model).count, 1)
    }

    func testATabThisMacIsSendingFromIsNotTaken() async throws {
        control.listed = [fakeSummary("first"), fakeSummary("second")]
        control.transcript = fakeSummary("first")
        control.leavesSendsUnanswered = true
        let model = try await makeModel()
        let tab = try blankTab(model)
        _ = try await attach(model, tab: tab, id: "first")
        let composer = model.conversationViewModel(for: try XCTUnwrap(pane(model, tab)), workspaceID: workspaceID(model))
        composer.draft = "on its way"
        try await waitUntil { composer.canSend }
        let sending = Task { await composer.send() }
        defer { sending.cancel() }
        try await waitUntil { composer.isSending }

        let result = try await attach(model, tab: tab, id: "second", replacing: "first")

        XCTAssertNotEqual(result.tabID, tab)
        XCTAssertEqual(pane(model, tab)?.conversationID, "first")
    }

    func testFolderHistoryThatCannotBeSavedDoesNotFailTheAttach() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        let tab = try blankTab(model)
        let blank = try XCTUnwrap(pane(model, tab))
        _ = model.conversationViewModel(for: blank, workspaceID: workspaceID(model))
        // A folder where the file goes makes every write to it fail.
        try FileManager.default.createDirectory(
            at: MyTermChannel.development.persistenceURL(applicationSupportDirectory: directory)
                .deletingLastPathComponent().appending(path: "conversation-picks.json"),
            withIntermediateDirectories: true)

        let result = try await attach(model, tab: tab, id: "one")

        XCTAssertEqual(result.tabID, tab)
        XCTAssertEqual(model.conversations.model(for: blank.paneID)?.conversationID, "one")
    }

    func testAttachNeverBindsATabInAnotherWorkspace() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        let other = try blankTab(model)
        let otherWorkspace = workspaceID(model)
        model.createWorkspace()

        let result = try await attach(model, tab: other, id: "one")

        XCTAssertNotEqual(result.tabID, other)
        XCTAssertEqual(result.workspaceID, workspaceID(model))
        XCTAssertNil(model.store.workspaces.first { $0.id == otherWorkspace }?
            .tab(id: other)?.conversationSession?.conversationID)
    }

    func testAWorkspaceThatHasGoneIsTheWrongTarget() async throws {
        let model = try await makeModel()

        do {
            _ = try await model.attachCompanionConversation(
                workspaceID: WorkspaceID(), groupID: TabGroupID(), tabID: nil,
                payload: RemoteConversationAttachPayload(conversationID: "one"), isCurrent: { true })
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error as? CompanionCommandError, .wrongTarget)
        }
    }

    func testAnExistingConversationOpensWithNewOnesTurnedOff() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        model.conversations.recordUsed()
        await model.setUsesConversations(false)

        let result = try await attach(model, tab: nil, id: "one")

        XCTAssertEqual(pane(model, result.tabID)?.conversationID, "one")
    }

    func testAnOpenPaneMovesToTheBoundConversationAndKeepsItsDraft() async throws {
        control.listed = [fakeSummary("one")]
        let model = try await makeModel()
        let tab = try blankTab(model)
        let blank = try XCTUnwrap(pane(model, tab))
        let before = model.conversationViewModel(for: blank, workspaceID: workspaceID(model))
        before.draft = "half written"

        _ = try await attach(model, tab: tab, id: "one")

        let after = try XCTUnwrap(model.conversations.model(for: blank.paneID))
        XCTAssertFalse(after === before)
        XCTAssertEqual(after.conversationID, "one")
        XCTAssertEqual(after.draft, "half written")
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
