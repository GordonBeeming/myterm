import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

@MainActor
final class CompanionHostTests: XCTestCase {
    func testBootstrapLinkDerivesCanonicalRelayWithoutLeakingTokenIntoOrigin() throws {
        let parsed = try CompanionHostModel.parseBootstrapLink(
            "  https://RELAY.example.com:8443/auth/register?state=test#bootstrap_token=example-token\n"
        )
        XCTAssertEqual(parsed.endpoint.canonicalOrigin, "https://relay.example.com:8443")
        XCTAssertEqual(parsed.token, "example-token")
    }

    func testRecoveryEnrollmentLinkDerivesRelayAndToken() throws {
        let parsed = try CompanionHostModel.parseBootstrapLink(
            "https://relay.example.com/auth/register#enrollment_token=recovery-test"
        )
        XCTAssertEqual(parsed.endpoint.canonicalOrigin, "https://relay.example.com")
        XCTAssertEqual(parsed.token, "recovery-test")
        XCTAssertThrowsError(try CompanionHostModel.parseBootstrapLink(
            "https://relay.example.com/auth/register#enrollment_token=one&bootstrap_token=two"
        ))
    }

    func testBootstrapLinkRejectsUnsafeOrIncompleteInput() {
        for value in [
            "http://relay.example.com/auth/register#bootstrap_token=test",
            "https://user:password@relay.example.com/auth/register#bootstrap_token=test",
            "https://relay.example.com/other#bootstrap_token=test",
            "https://relay.example.com/auth/register",
            "https://relay.example.com/auth/register#bootstrap_token=",
            "https://relay.example.com/auth/register#bootstrap_token=one&bootstrap_token=two"
        ] {
            XCTAssertThrowsError(try CompanionHostModel.parseBootstrapLink(value))
        }
    }

    func testPastedBootstrapLinkUpdatesRelayAndInvalidEditsPreserveIt() throws {
        let host = try model().companionHost
        host.relayText = "https://old.example.com"
        host.updateRelayFromBootstrapLink("https://new.example.com/auth/register#bootstrap_token=test")
        XCTAssertEqual(host.relayText, "https://new.example.com")
        host.updateRelayFromBootstrapLink("incomplete")
        XCTAssertEqual(host.relayText, "https://new.example.com")
    }

    func testLinkedRelayStatePersistsOnlyAfterAuthReferenceIsSaved() async throws {
        let suite = "myterm-linked-relay-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = try model()
        let secrets = MemorySecrets()
        let host = CompanionHostModel(
            appModel: app, channel: .development, storageNamespace: "linked-relay",
            secrets: secrets, defaults: defaults
        )
        XCTAssertFalse(host.hasLinkedRelay)
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let record = TokenRecord(
            relay: relay, accountID: UUID(), deviceID: UUID(),
            accessToken: "access", refreshToken: "refresh", expiresAt: .distantFuture
        )

        try await host.installAuthenticatedSessionForTesting(record)

        XCTAssertTrue(host.hasLinkedRelay)
        let restored = CompanionHostModel(
            appModel: app, channel: .development, storageNamespace: "linked-relay",
            secrets: secrets, defaults: defaults
        )
        XCTAssertTrue(restored.hasLinkedRelay)
    }

    func testWorkerLinkPreparationRejectsAnOlderAuthoritySnapshot() async throws {
        guard let binary = ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] else {
            throw XCTSkip("Set MYTERM_ENROLLMENT_RUST_BINARY to the compiled native enrollment authority")
        }
        let executable = URL(fileURLWithPath: binary)
        let temporary = FileManager.default.temporaryDirectory.appending(path: "myterm-worker-link-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: temporary) }
            catch { XCTFail("Could not remove temporary worker link state: \(error)") }
        }
        let directory = temporary.appending(path: "worker-authorities")
        let links = CompanionWorkerLinkStore(secrets: MemorySecrets(), authorityDirectory: directory)
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let accountID = UUID()
        let link = try await links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
        let partition = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let approver = try link.approver
        let anchor = try link.account.anchor
        let actor = EnrollmentSigningIdentity(approver.publicKey)
        let request = IssueEnrollmentCredential(account: anchor, creator: actor,
            holder: EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey), mode: .reusable)
        let authority = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: partition)
        try await links.recordEstablishedRelayLocation(link, executable: executable)
        let signed = try await authority.issue(SignedAccountEnrollment(request, signer: approver))
        let binding = try await authority.bootstrap(firstClient: approver)
        let routingSigner = try binding.verifiedAuthority(pinnedAnchor: anchor)
        let receipt = try await authority.relayLocation(binding: binding, pinnedAnchor: anchor)
        let location = try XCTUnwrap(receipt).verify(EnrollmentRelayLocation.self, signer: routingSigner)
        XCTAssertEqual(location.relayOrigin, relay.canonicalOrigin)
        XCTAssertEqual(location.relayAccountId, accountID.uuidString.lowercased())
        let credential = try ServerEnrollmentCredential.verified(signed, binding: binding, pinnedAnchor: anchor)
        var lastRemoval: SignedAccountEnrollment?
        for _ in 1..<128 {
            let target = EnrollmentSigningIdentity(Curve25519.Signing.PrivateKey().publicKey)
            let removal = ManageServerEnrollment(account: anchor, actor: actor, change: .removeIdentity(target))
            lastRemoval = try await authority.manage(SignedAccountEnrollment(removal, signer: approver))
        }
        let snapshotEvent = try XCTUnwrap(lastRemoval).verify(EnrollmentMembershipEvent.self, signer: routingSigner)
        let backup = temporary.appending(path: "backup")
        try FileManager.default.copyItem(at: partition, to: backup)

        try await links.revokeDeploymentCredential(credential.id, relay: relay, accountID: accountID, executable: executable)
        let current = temporary.appending(path: "current")
        try FileManager.default.moveItem(at: partition, to: current)
        try FileManager.default.moveItem(at: backup, to: partition)
        do {
            _ = try await links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
            XCTFail("Expected rollback to prevent preparation of the worker link")
        } catch {
            XCTAssertEqual(error as? AccountEnrollmentError, .localAuthorityFailed)
        }
        try FileManager.default.moveItem(at: partition, to: backup)
        try FileManager.default.moveItem(at: current, to: partition)
        try await links.revokeDeploymentCredential(credential.id, relay: relay, accountID: accountID, executable: executable)
        let events = try await authority.events(after: snapshotEvent.sequence)
        XCTAssertEqual(events.count, 1)
        let revoked = try XCTUnwrap(events.last).verify(EnrollmentMembershipEvent.self, signer: routingSigner)
        XCTAssertEqual(revoked.change, .revokeCredential(credential.id))

        async let first = links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
        async let second = links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
        async let catalog = links.deploymentCredentials(relay: relay, accountID: accountID, executable: executable)
        let (prepared, credentials) = try await ([first, second], catalog)
        XCTAssertEqual(prepared.map(\.anchor), [anchor, anchor])
        XCTAssertEqual(credentials.credentials.map(\.credential.id), [credential.id])
        XCTAssertEqual(credentials.credentials.map(\.revoked), [true])

        let saved = try await links.load(relay: relay, accountID: accountID)
        XCTAssertEqual(saved?.anchor, link.anchor)
    }

    func testLostRevocationReceiptStillPreventsAuthorityRollback() async throws {
        guard let binary = ProcessInfo.processInfo.environment["MYTERM_ENROLLMENT_RUST_BINARY"] else {
            throw XCTSkip("Set MYTERM_ENROLLMENT_RUST_BINARY to the compiled native enrollment authority")
        }
        let executable = URL(fileURLWithPath: binary)
        let temporary = FileManager.default.temporaryDirectory.appending(path: "myterm-lost-revoke-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: temporary) }
            catch { XCTFail("Could not remove temporary worker link state: \(error)") }
        }
        let directory = temporary.appending(path: "worker-authorities")
        let links = CompanionWorkerLinkStore(secrets: MemorySecrets(), authorityDirectory: directory)
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.test")))
        let accountID = UUID()
        _ = try await links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
        let destination = temporary.appending(path: "deployment.json")
        let credential = try await links.exportDeploymentCredential(
            relay: relay, accountID: accountID, executable: executable, lifetimeSeconds: 86_400, destination: destination
        )
        let partition = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let backup = temporary.appending(path: "backup")
        try FileManager.default.copyItem(at: partition, to: backup)
        let native = temporary.appending(path: "native-authority")
        try FileManager.default.createSymbolicLink(at: native, withDestinationURL: executable)
        let wrapper = temporary.appending(path: "drop-manage-response")
        let script = #"""
            #!/bin/sh
            request=$(/bin/cat) || exit "$?"
            case "$request" in
              *'"operation":"manage"'*)
                if [ -f "${0%/*}/commit-revoke" ]; then
                  printf '%s' "$request" | "${0%/*}/native-authority" "$@" >/dev/null || exit "$?"
                fi
                printf '{}'
                ;;
              *) printf '%s' "$request" | "${0%/*}/native-authority" "$@" ;;
            esac
            """#
        try Data(script.utf8).write(to: wrapper)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)

        do {
            try await links.revokeDeploymentCredential(credential.id, relay: relay, accountID: accountID, executable: wrapper)
            XCTFail("Expected uncertainty when verified history does not confirm a revocation")
        } catch {
            XCTAssertEqual(error as? AccountEnrollmentError, .deploymentRevokeUncertain(credential.id))
        }

        try Data().write(to: temporary.appending(path: "commit-revoke"))
        try await links.revokeDeploymentCredential(credential.id, relay: relay, accountID: accountID, executable: wrapper)
        let current = temporary.appending(path: "current")
        try FileManager.default.moveItem(at: partition, to: current)
        try FileManager.default.moveItem(at: backup, to: partition)

        do {
            _ = try await links.prepare(relay: relay, accountID: accountID, authorityExecutable: executable)
            XCTFail("Expected the recovered revocation checkpoint to block the older snapshot")
        } catch {
            XCTAssertEqual(error as? AccountEnrollmentError, .localAuthorityFailed)
        }
    }

    private final class MemorySecrets: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: Data] = [:]
        func read(account: String) throws -> Data? {
            lock.withLock { values[account] }
        }
        func write(_ data: Data, account: String) throws {
            lock.withLock { values[account] = data }
        }
        func delete(account: String) throws {
            _ = lock.withLock { values.removeValue(forKey: account) }
        }
    }
    private func model() throws -> AppModel {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-companion-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return try AppModel(
            applicationSupportDirectory: directory,
            terminalEngine: nil,
            startsTerminalProcesses: false,
            browserLauncherURL: nil
        )
    }

    private func data<Value: Encodable>(_ value: Value) throws -> Data {
        try JSONEncoder().encode(value)
    }

    private func metadata(
        workspaceID: WorkspaceID? = nil,
        folderID: WorkspaceFolderID? = nil,
        groupID: TabGroupID? = nil,
        tabID: TabID? = nil
    ) -> MessageMetadata {
        MessageMetadata(
            requestID: UUID(),
            hostID: UUID(),
            runtimeID: UUID(),
            workspaceID: workspaceID?.rawValue,
            folderID: folderID?.rawValue,
            groupID: groupID?.rawValue,
            tabID: tabID?.rawValue
        )
    }

    func testRemoteWorkspaceRenameIsPersistedAndPublishedAndRejectsInvalidTitles() throws {
        let model = try model()
        let workspaceID = try XCTUnwrap(model.store.workspaces.first?.id)
        let target = metadata(workspaceID: workspaceID)
        _ = try model.performCompanionCommand(metadata: target, command: CommandParameters(
            operation: .workspaceRename, payload: try data(RemoteRenamePayload(title: "  Renamed from phone  "))))
        XCTAssertEqual(model.store.workspaces.first(where: { $0.id == workspaceID })?.title, "Renamed from phone")
        XCTAssertEqual(model.companionWorkspaceProjection().workspaces.first(where: { $0.id == workspaceID })?.title,
                       "Renamed from phone")
        for title in [" ", String(repeating: "x", count: 257), String(repeating: "é", count: 129)] {
            XCTAssertThrowsError(try model.performCompanionCommand(metadata: target, command: CommandParameters(
                operation: .workspaceRename, payload: try data(RemoteRenamePayload(title: title)))))
        }
        XCTAssertEqual(model.store.workspaces.first(where: { $0.id == workspaceID })?.title, "Renamed from phone")
        let boundary = String(repeating: "é", count: 128)
        _ = try model.performCompanionCommand(metadata: target, command: CommandParameters(
            operation: .workspaceRename, payload: try data(RemoteRenamePayload(title: boundary))))
        XCTAssertEqual(model.store.workspaces.first(where: { $0.id == workspaceID })?.title, boundary)
    }

    func testAutomaticWorkspaceCreationUsesViewedContextAndUnusedNames() throws {
        let model = try model()
        let desktopID = model.store.selectedWorkspaceID
        let folderID = try model.store.createFolder(title: "Viewed folder")
        let sourceID = try model.store.createWorkspace(title: "Viewed workspace", folderID: folderID,
                                                      selectsCreatedWorkspace: false)
        let source = try XCTUnwrap(model.store.workspaces.first { $0.id == sourceID })
        let group = try XCTUnwrap(source.focusedTabGroup)
        let tab = try XCTUnwrap(group.selectedTab)
        let directory = FileManager.default.temporaryDirectory.standardizedFileURL
        try model.store.updateTerminalWorkingDirectory(workspaceID: sourceID, tabGroupID: group.id,
                                                       tabID: tab.id, workingDirectory: directory)
        try model.store.updateGlobalSettings { $0.newSessionWorkingDirectory = .activePane }
        var titles: Set<String> = []
        for _ in 0..<2 {
            let result = try XCTUnwrap(model.performCompanionCommand(
                metadata: metadata(workspaceID: sourceID),
                command: CommandParameters(operation: .workspaceCreate,
                                            payload: try data(RemoteWorkspaceCreatePayload()))
            ))
            let id = try JSONDecoder().decode(RemoteIdentifierResult.self, from: result).id
            let created = try XCTUnwrap(model.store.workspaces.first { $0.id.rawValue == id })
            XCTAssertEqual(created.folderID, folderID)
            XCTAssertTrue(created.title.hasPrefix("Workspace "))
            XCTAssertTrue(titles.insert(created.title).inserted)
            XCTAssertEqual(created.selectedTab?.terminalSession?.workingDirectory?.standardizedFileURL, directory)
        }
        XCTAssertEqual(model.store.selectedWorkspaceID, desktopID)
        XCTAssertThrowsError(try model.createCompanionWorkspace(title: nil, folderID: nil,
                                                               sourceWorkspaceID: WorkspaceID()))
    }

    func testExplicitFolderWorkspaceCreationInheritsDestinationSettings() throws {
        let model = try model()
        let desktopID = model.store.selectedWorkspaceID
        let sourceFolder = try model.store.createFolder(title: "Source")
        let destinationFolder = try model.store.createFolder(title: "Destination")
        let sourceID = try model.store.createWorkspace(title: "Viewed workspace", folderID: sourceFolder,
                                                      selectsCreatedWorkspace: false)
        try model.store.updateFolderSettings(sourceFolder) { $0.fontSize = 14 }
        try model.store.updateFolderSettings(destinationFolder) { $0.fontSize = 21 }
        let result = try XCTUnwrap(model.performCompanionCommand(
            metadata: metadata(workspaceID: sourceID),
            command: CommandParameters(operation: .workspaceCreate,
                payload: try data(RemoteWorkspaceCreatePayload(folderID: destinationFolder)))
        ))
        let id = WorkspaceID(rawValue: try JSONDecoder().decode(RemoteIdentifierResult.self, from: result).id)
        let created = try XCTUnwrap(model.store.workspaces.first { $0.id == id })
        XCTAssertEqual(created.folderID, destinationFolder)
        XCTAssertEqual(try model.store.resolvedSettings(for: id).fontSize, 21)
        XCTAssertEqual(model.store.selectedWorkspaceID, desktopID)
        try model.store.updateFolderSettings(destinationFolder) { $0.fontSize = 24 }
        XCTAssertEqual(try model.store.resolvedSettings(for: id).fontSize, 24,
                       "Folder preferences must remain inherited after creation")
        let projected = try XCTUnwrap(model.companionWorkspaceProjection().workspaces.first { $0.id == id })
        XCTAssertEqual(projected.preferences?.fontSize, 24)
        XCTAssertThrowsError(try model.performCompanionCommand(
            metadata: metadata(workspaceID: sourceID),
            command: CommandParameters(operation: .workspaceCreate,
                payload: try data(RemoteWorkspaceCreatePayload(folderID: WorkspaceFolderID())))
        )) { error in
            XCTAssertEqual(error as? CompanionCommandError, .wrongTarget)
        }
    }

    func testExplicitFolderWorkingDirectoryPolicyOverridesViewedPaneDirectory() throws {
        let model = try model()
        let sourceFolder = try model.store.createFolder(title: "Source")
        let destinationFolder = try model.store.createFolder(title: "Destination")
        let sourceID = try model.store.createWorkspace(title: "Viewed workspace", folderID: sourceFolder,
                                                      selectsCreatedWorkspace: false)
        let source = try XCTUnwrap(model.store.workspaces.first { $0.id == sourceID })
        let group = try XCTUnwrap(source.focusedTabGroup)
        let tab = try XCTUnwrap(group.selectedTab)
        let directory = FileManager.default.temporaryDirectory.standardizedFileURL
        try model.store.updateTerminalWorkingDirectory(workspaceID: sourceID, tabGroupID: group.id,
                                                       tabID: tab.id, workingDirectory: directory)
        try model.store.updateFolderSettings(sourceFolder) { $0.newSessionWorkingDirectory = .activePane }
        try model.store.updateFolderSettings(destinationFolder) {
            $0.newSessionWorkingDirectory = .custom(FileManager.default.homeDirectoryForCurrentUser)
        }

        func create(in folderID: WorkspaceFolderID?) throws -> URL? {
            let result = try XCTUnwrap(model.performCompanionCommand(
                metadata: metadata(workspaceID: sourceID),
                command: CommandParameters(operation: .workspaceCreate,
                    payload: try data(RemoteWorkspaceCreatePayload(folderID: folderID)))
            ))
            let id = try JSONDecoder().decode(RemoteIdentifierResult.self, from: result).id
            let created = try XCTUnwrap(model.store.workspaces.first { $0.id.rawValue == id })
            return created.selectedTab?.terminalSession?.workingDirectory?.standardizedFileURL
        }

        XCTAssertEqual(try create(in: destinationFolder),
                       FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL)
        XCTAssertEqual(try create(in: sourceFolder), directory)
        XCTAssertEqual(try create(in: nil), directory)
    }

    func testAutomaticFolderNamesAreAssignedOnTheHost() throws {
        let model = try model()
        _ = try model.store.createFolder(title: "Folder 1")
        for expected in ["Folder 2", "Folder 3"] {
            let result = try XCTUnwrap(model.performCompanionCommand(metadata: metadata(), command:
                CommandParameters(operation: .folderCreate, payload: try data(RemoteFolderCreatePayload()))))
            let id = try JSONDecoder().decode(RemoteIdentifierResult.self, from: result).id
            XCTAssertEqual(model.store.folders.first { $0.id.rawValue == id }?.title, expected)
        }
    }

    func testRemoteWorkspaceAndTabCreationPreserveDesktopSelection() throws {
        let model = try model()
        let desktopWorkspaceID = model.store.selectedWorkspaceID
        let workspaceResult = try XCTUnwrap(model.performCompanionCommand(
            metadata: metadata(),
            command: CommandParameters(
                operation: .workspaceCreate,
                payload: try data(RemoteWorkspaceCreatePayload(title: "Phone workspace"))
            )
        ))
        let remoteID = WorkspaceID(
            rawValue: try JSONDecoder().decode(RemoteIdentifierResult.self, from: workspaceResult).id
        )
        let remoteWorkspace = try XCTUnwrap(model.store.workspaces.first { $0.id == remoteID })
        let group = try XCTUnwrap(remoteWorkspace.focusedTabGroup)
        let selectedTabID = group.selectedTabID

        _ = try model.performCompanionCommand(
            metadata: metadata(workspaceID: remoteID, groupID: group.id),
            command: CommandParameters(
                operation: .tabCreate,
                payload: try data(RemoteTabCreatePayload(kind: .terminal))
            )
        )

        let updated = try XCTUnwrap(model.store.workspaces.first { $0.id == remoteID })
        XCTAssertEqual(model.store.selectedWorkspaceID, desktopWorkspaceID)
        XCTAssertEqual(updated.focusedTabGroupID, group.id)
        XCTAssertEqual(updated.group(id: group.id)?.selectedTabID, selectedTabID)
        XCTAssertEqual(updated.group(id: group.id)?.tabs.count, 2)
    }

    func testWrongWorkspaceGroupAssociationIsRejected() throws {
        let model = try model()
        let first = model.store.selectedWorkspace
        let secondID = try model.store.createWorkspace(
            title: "Second",
            selectsCreatedWorkspace: false
        )
        let second = try XCTUnwrap(model.store.workspaces.first { $0.id == secondID })
        let secondGroup = try XCTUnwrap(second.focusedTabGroup)
        let secondTab = secondGroup.selectedTab

        XCTAssertThrowsError(try model.performCompanionCommand(
            metadata: metadata(
                workspaceID: first.id,
                groupID: secondGroup.id,
                tabID: secondTab.id
            ),
            command: CommandParameters(
                operation: .tabRename,
                payload: try data(RemoteRenamePayload(title: "Wrong target"))
            )
        )) { error in
            XCTAssertEqual(error as? CompanionCommandError, .wrongTarget)
        }
    }

    func testPhoneMarkReadClearsFinishedAttentionWithoutChangingDesktopFocus() throws {
        let model = try model()
        let workspace = model.store.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let tab = group.selectedTab
        model.agentAttention[tab.id] = .finished

        _ = try model.performCompanionCommand(
            metadata: metadata(workspaceID: workspace.id, groupID: group.id, tabID: tab.id),
            command: CommandParameters(
                operation: .markRead,
                payload: try data(RemoteEmptyPayload())
            )
        )

        XCTAssertNil(model.agentAttention[tab.id])
        XCTAssertEqual(model.store.selectedWorkspaceID, workspace.id)
        XCTAssertEqual(model.store.selectedWorkspace.focusedTabGroupID, group.id)
    }

    func testRemoteSplitPreservesDesktopAndRemoteWorkspaceFocus() throws {
        let model = try model()
        let desktopID = model.store.selectedWorkspaceID
        let remoteID = try model.store.createWorkspace(
            title: "Remote",
            selectsCreatedWorkspace: false
        )
        let remote = try XCTUnwrap(model.store.workspaces.first { $0.id == remoteID })
        let group = try XCTUnwrap(remote.focusedTabGroup)
        let movedTabID = try model.store.addTerminalTab(
            to: remoteID,
            tabGroupID: group.id,
            selectsCreatedTab: false
        )

        _ = try model.performCompanionCommand(
            metadata: metadata(workspaceID: remoteID, groupID: group.id, tabID: movedTabID),
            command: CommandParameters(
                operation: .tabSplit,
                payload: try data(RemoteTabSplitPayload(targetGroupID: group.id, edge: .right))
            )
        )

        let updated = try XCTUnwrap(model.store.workspaces.first { $0.id == remoteID })
        XCTAssertEqual(model.store.selectedWorkspaceID, desktopID)
        XCTAssertEqual(updated.focusedTabGroupID, group.id)
        XCTAssertEqual(updated.orderedGroups.count, 2)
        let projected = try XCTUnwrap(
            model.companionWorkspaceProjection().workspaces.first { $0.id == remoteID }
        )
        XCTAssertEqual(projected.focusedGroupID, updated.focusedTabGroupID)
        XCTAssertEqual(projected.layout?.orderedGroupIDs, updated.orderedGroups.map(\.id))
        XCTAssertEqual(
            projected.groups.map(\.selectedTabID),
            updated.orderedGroups.map { Optional($0.selectedTabID) }
        )
        guard let projectedLayout = projected.layout,
              case .split(let projectedID, let projectedOrientation, _, let projectedWeights) = projectedLayout,
              case .split(let sourceID, let sourceOrientation, _, let sourceWeights) = updated.layout else {
            return XCTFail("Expected the projected workspace to preserve its split root")
        }
        XCTAssertEqual(projectedID, sourceID)
        XCTAssertEqual(projectedOrientation, sourceOrientation)
        XCTAssertEqual(projectedWeights, sourceWeights)
    }

    func testProjectionCarriesRuntimeMetadataWithoutRecentTerminalText() throws {
        let model = try model()
        let workspace = model.store.selectedWorkspace
        let group = try XCTUnwrap(workspace.focusedTabGroup)
        let tab = group.selectedTab
        let secretText = "projection-must-not-contain-this-output"
        try model.store.updateTerminalRecentText(
            workspaceID: workspace.id,
            tabGroupID: group.id,
            tabID: tab.id,
            recentText: secretText
        )
        try model.store.updateTerminalWorkingDirectory(
            workspaceID: workspace.id,
            tabGroupID: group.id,
            tabID: tab.id,
            workingDirectory: FileManager.default.temporaryDirectory
        )
        model.agentAttention[tab.id] = .awaitingInput
        try model.store.updateWorkspaceSettings(workspace.id) { overrides in
            overrides.fontSize = 17
            overrides.terminalTheme = .solarizedDark
        }

        let projection = model.companionWorkspaceProjection()
        XCTAssertEqual(projection.workspaces.first?.preferences?.fontSize, 17)
        XCTAssertEqual(projection.workspaces.first?.preferences?.terminalTheme, .solarizedDark)
        let projectedTab = try XCTUnwrap(projection.workspaces.first?.groups.first?.tabs.first)
        XCTAssertEqual(projectedTab.agentActivity, .awaitingInput)
        XCTAssertEqual(projectedTab.kind, .terminal)
        XCTAssertNotNil(projectedTab.workingDirectory)
        XCTAssertNil(projectedTab.isRunning)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(projection), as: UTF8.self).contains(secretText))
    }

    func testCompanionDefaultsArePartitionedBySupportDirectoryNamespace() {
        let suite = "myterm-companion-defaults-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = CompanionConfigurationStore(
            channel: .development,
            namespace: "test-one",
            defaults: defaults
        )
        let second = CompanionConfigurationStore(
            channel: .development,
            namespace: "test-two",
            defaults: defaults
        )

        first.relayText = "https://one.example"
        first.connectionEnabled = true

        XCTAssertEqual(first.relayText, "https://one.example")
        XCTAssertTrue(first.connectionEnabled)
        XCTAssertEqual(second.relayText, "")
        XCTAssertFalse(second.connectionEnabled)
    }

    func testNotificationGrantPersistenceIsScopedToThePairedDevice() async throws {
        let store = CompanionNotificationGrantStore(secrets: MemorySecrets())
        let firstDevice = UUID()
        let secondDevice = UUID()
        let grant = try NotificationGrantRegistration(
            gatewayOrigin: RelayEndpoint(URL(string: "https://push.example")!),
            recipientID: UUID(),
            grantID: UUID(),
            grantToken: "grant-token",
            recipientEncryptionPublicKey: P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        )

        try await store.save(grant, deviceID: firstDevice)

        let loaded = try await store.load()
        XCTAssertEqual(loaded[firstDevice], grant)
        XCTAssertNil(loaded[secondDevice])
        try await store.remove(deviceID: firstDevice)
        let afterRemoval = try await store.load()
        XCTAssertTrue(afterRemoval.isEmpty)
    }

    func testOldRuntimeAndWrongHelloTargetAreRejected() throws {
        let hostID = UUID()
        let runtimeID = UUID()
        XCTAssertThrowsError(try CompanionHostSecurity.validateApplicationMetadata(
            MessageMetadata(hostID: hostID, runtimeID: UUID()),
            hostID: hostID,
            runtimeID: runtimeID
        )) { error in
            XCTAssertEqual(error as? RemoteError, .wrongPeer)
        }

        let endpoint = try RelayEndpoint(URL(string: "https://relay.example")!)
        XCTAssertThrowsError(try CompanionHostSecurity.validateInitialHelloBinding(
            ChannelBinding(
                relay: endpoint,
                accountID: UUID(),
                hostID: hostID,
                runtimeID: nil,
                epoch: UUID(),
                senderID: UUID(),
                recipientID: UUID(),
                purpose: .hello,
                direction: .clientToHost
            ),
            endpoint: endpoint,
            accountID: UUID(),
            hostID: hostID
        )) { error in
            XCTAssertEqual(error as? RemoteError, .wrongPeer)
        }
    }

    func testPushJournalIsBoundedAndDeduplicatesEventIDs() async throws {
        let store = CompanionPushJournalStore(secrets: MemorySecrets())
        let deviceID = UUID()
        let eventID = UUID()
        let json = """
        {"event_id":"\(eventID.uuidString)","timestamp":1,"ciphertext":"YQ","host_signature":"Yg"}
        """
        let request = try JSONDecoder().decode(
            PushNotificationRequest.self,
            from: Data(json.utf8)
        )
        let entry = CompanionPushJournalEntry(deviceID: deviceID, request: request)

        try await store.append(entry)
        try await store.append(entry)

        let entries = try await store.entries()
        XCTAssertEqual(entries, [entry])

        for index in 0..<65 {
            try await store.append(
                CompanionPushJournalEntry(
                    deviceID: deviceID,
                    request: PushNotificationRequest(
                        eventID: UUID(),
                        timestamp: Int64(index + 2),
                        ciphertext: Data([UInt8(index)]),
                        hostSignature: Data([1])
                    )
                )
            )
        }
        let boundedEntries = try await store.entries()
        XCTAssertEqual(boundedEntries.count, 64)
    }

    func testImageAbortFreesOnlyItsTransferAndRejectsLateChunks() throws {
        let assembler = CompanionImageAssembler()
        let connection = UUID()
        let session = TerminalSessionID()
        let lease = UUID()
        let generation = UUID()
        var partials: [RemoteImageChunkPayload] = []
        for _ in 0..<CompanionImageAssembler.maximumTransfers {
            let partial = try RemoteImageChunkPayload(transferID: UUID(), leaseID: lease, generation: generation,
                contentType: .png, chunkIndex: 0, chunkCount: 2, totalBytes: 4, bytes: Data([1, 2]))
            partials.append(partial)
            XCTAssertNil(try assembler.ingest(partial, connectionID: connection, sessionID: session))
        }
        let extra = try RemoteImageChunkPayload(transferID: UUID(), leaseID: lease, generation: generation,
            contentType: .png, chunkIndex: 0, chunkCount: 2, totalBytes: 4, bytes: Data([1, 2]))
        let first = try XCTUnwrap(partials.first)
        assembler.cancel(connectionID: UUID(), sessionID: session, transferID: first.transferID)
        XCTAssertThrowsError(try assembler.ingest(extra, connectionID: connection, sessionID: session))
        assembler.cancel(connectionID: connection, sessionID: session, transferID: first.transferID)
        XCTAssertNil(try assembler.ingest(extra, connectionID: connection, sessionID: session))
        XCTAssertThrowsError(try assembler.ingest(first, connectionID: connection, sessionID: session),
                             "A late chunk must not recreate the cancelled upload")
        assembler.cancel(connectionID: connection, sessionID: session, transferID: first.transferID)
    }

    func testImageAssemblerRejectsDuplicateMismatchedOversizedAndExpiredTransfers() throws {
        let assembler = CompanionImageAssembler()
        let connectionID = UUID()
        let sessionID = TerminalSessionID()
        let transferID = UUID()
        let leaseID = UUID()
        let generation = UUID()
        let start = Date(timeIntervalSince1970: 1_000)
        let first = try RemoteImageChunkPayload(
            transferID: transferID,
            leaseID: leaseID,
            generation: generation,
            contentType: .png,
            chunkIndex: 0,
            chunkCount: 2,
            totalBytes: 4,
            bytes: Data([1, 2])
        )
        XCTAssertNil(try assembler.ingest(
            first,
            connectionID: connectionID,
            sessionID: sessionID,
            now: start
        ))
        XCTAssertThrowsError(try assembler.ingest(
            first,
            connectionID: connectionID,
            sessionID: sessionID,
            now: start
        )) { error in
            XCTAssertEqual(error as? RemoteError, .replayedMessage)
        }

        let mismatched = try RemoteImageChunkPayload(
            transferID: transferID,
            leaseID: leaseID,
            generation: generation,
            contentType: .jpeg,
            chunkIndex: 1,
            chunkCount: 2,
            totalBytes: 4,
            bytes: Data([3, 4])
        )
        XCTAssertThrowsError(try assembler.ingest(
            mismatched,
            connectionID: connectionID,
            sessionID: sessionID,
            now: start
        )) { error in
            XCTAssertEqual(error as? RemoteError, .invalidMessage)
        }

        let expiringTransfer = UUID()
        let expiring = try RemoteImageChunkPayload(
            transferID: expiringTransfer,
            leaseID: leaseID,
            generation: generation,
            contentType: .png,
            chunkIndex: 0,
            chunkCount: 2,
            totalBytes: 4,
            bytes: Data([1, 2])
        )
        XCTAssertNil(try assembler.ingest(
            expiring,
            connectionID: connectionID,
            sessionID: sessionID,
            now: start
        ))
        XCTAssertEqual(assembler.expire(now: start.addingTimeInterval(31)).count, 1)
        XCTAssertThrowsError(try assembler.ingest(
            expiring,
            connectionID: connectionID,
            sessionID: sessionID,
            now: start.addingTimeInterval(31)
        )) { error in
            XCTAssertEqual(error as? RemoteError, .checkpointExpired)
        }

        XCTAssertThrowsError(try RemoteImageChunkPayload(
            transferID: UUID(),
            leaseID: leaseID,
            generation: generation,
            contentType: .png,
            chunkIndex: 0,
            chunkCount: 1,
            totalBytes: RemoteImageChunkPayload.maximumTotalBytes + 1,
            bytes: Data([1])
        ))
    }

    func testImageAssemblerRestoresOriginalChunkOrder() throws {
        let assembler = CompanionImageAssembler()
        let connectionID = UUID()
        let sessionID = TerminalSessionID()
        let transferID = UUID()
        let leaseID = UUID()
        let generation = UUID()
        let second = try RemoteImageChunkPayload(
            transferID: transferID, leaseID: leaseID, generation: generation,
            contentType: .jpeg, chunkIndex: 1, chunkCount: 2, totalBytes: 5,
            bytes: Data([4, 5])
        )
        let first = try RemoteImageChunkPayload(
            transferID: transferID, leaseID: leaseID, generation: generation,
            contentType: .jpeg, chunkIndex: 0, chunkCount: 2, totalBytes: 5,
            bytes: Data([1, 2, 3])
        )

        XCTAssertNil(try assembler.ingest(
            second,
            connectionID: connectionID,
            sessionID: sessionID
        ))
        let assembled = try XCTUnwrap(assembler.ingest(
            first,
            connectionID: connectionID,
            sessionID: sessionID
        ))

        XCTAssertEqual(assembled.bytes, Data([1, 2, 3, 4, 5]))
        XCTAssertEqual(assembled.leaseID, leaseID)
        XCTAssertEqual(assembled.generation, generation)
    }

    func testReconnectPolicyIsJitteredAndBoundedWithoutGivingUp() {
        let policy = CompanionReconnectPolicy(maximumExponent: 3, maximumDelay: 6)

        XCTAssertEqual(policy.delay(attempt: 0, jitter: 0), 0.8, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 0, jitter: 1), 1.2, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 99, jitter: 1), 6, accuracy: 0.001)
        XCTAssertEqual(policy.delay(attempt: 99, jitter: -10), 4.8, accuracy: 0.001)
    }

    func testConnectionFenceRejectsCallbacksFromAnOlderReader() {
        var fence = CompanionConnectionFence()
        let first = fence.begin()
        let second = fence.begin()

        XCTAssertFalse(fence.accepts(first))
        XCTAssertTrue(fence.accepts(second))
        fence.invalidate()
        XCTAssertFalse(fence.accepts(second))
    }

    func testLatePreviousControllerPacketDoesNotRevokeTakeoverLease() throws {
        let firstConnection = UUID()
        let currentConnection = UUID()
        let now = Date(timeIntervalSince1970: 100)
        var state = ControllerLeaseState(duration: 30)
        let old = try state.acquire(connectionID: firstConnection, now: now)
        let current = state.takeover(connectionID: currentConnection, now: now)

        XCTAssertFalse(state.authorizes(
            leaseID: old.leaseID,
            connectionID: firstConnection,
            now: now
        ))
        XCTAssertEqual(state.lease, current)
        XCTAssertTrue(state.authorizes(
            leaseID: current.leaseID,
            connectionID: currentConnection,
            now: now
        ))
    }

    func testOutboundQueueDrainsLargeBurstInOrderAndReclaimsCapacity() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .outbound)
        let drained = expectation(description: "burst drained")
        var received: [Int] = []
        for index in 0..<4_096 {
            try queue.enqueue(cost: 256) {
                received.append(index)
                if index == 4_095 { drained.fulfill() }
            }
        }
        XCTAssertThrowsError(try queue.enqueue(cost: 1) {}) { error in
            let overflow = error as? CompanionConnectionWorkQueue.Overflow
            XCTAssertEqual(overflow?.reason, .itemCount)
            XCTAssertEqual(overflow?.queuedItems, 4_096)
            XCTAssertEqual(overflow?.queuedBytes, 4_096 * 256)
        }
        await fulfillment(of: [drained], timeout: 5)
        XCTAssertEqual(received, Array(0..<4_096))
        XCTAssertNoThrow(try queue.enqueue(cost: 32 * 1_024 * 1_024) {})
        queue.cancel()
    }

    func testQueueReusesConsumedSlotsWhileAnOperationIsSuspended() async throws {
        let queue = CompanionConnectionWorkQueue(limits: .init(maximumItems: 4, maximumBytes: 16))
        let started = expectation(description: "first operation started")
        let finished = expectation(description: "refilled queue drained")
        var release: CheckedContinuation<Void, Never>?
        var order: [Int] = []
        defer { release?.resume(); queue.cancel() }
        try queue.enqueue(cost: 4) {
            order.append(0)
            await withCheckedContinuation {
                release = $0
                started.fulfill()
            }
        }
        for index in 1..<4 {
            try queue.enqueue(cost: 4) { order.append(index) }
        }
        await fulfillment(of: [started], timeout: 1)
        try queue.enqueue(cost: 4) {
            order.append(4)
            finished.fulfill()
        }
        XCTAssertThrowsError(try queue.enqueue(cost: 1) {}) { error in
            let overflow = error as? CompanionConnectionWorkQueue.Overflow
            XCTAssertEqual(overflow?.queuedItems, 4)
            XCTAssertEqual(overflow?.queuedBytes, 16)
        }
        release?.resume()
        release = nil
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertEqual(order, Array(0...4))
    }

    func testOutboundQueueKeepsByteBudgetAndReportsOverflowReason() throws {
        let queue = CompanionConnectionWorkQueue(limits: .outbound)
        defer { queue.cancel() }
        let limit = 32 * 1_024 * 1_024
        for _ in 0..<32 { try queue.enqueue(cost: 1_024 * 1_024) {} }
        XCTAssertThrowsError(try queue.enqueue(cost: 1) {}) { error in
            let overflow = error as? CompanionConnectionWorkQueue.Overflow
            XCTAssertEqual(overflow?.reason, .totalBytes)
            XCTAssertEqual(overflow?.queuedItems, 32)
            XCTAssertEqual(overflow?.queuedBytes, limit)
            XCTAssertEqual(overflow?.incomingBytes, 1)
            XCTAssertTrue(error.localizedDescription.contains("pending byte limit"))
        }
        queue.cancel()
        XCTAssertThrowsError(try queue.enqueue(cost: limit + 1) {}) { error in
            XCTAssertEqual((error as? CompanionConnectionWorkQueue.Overflow)?.reason, .messageSize)
        }
        XCTAssertThrowsError(try queue.enqueue(cost: -1) {}) { error in
            XCTAssertEqual((error as? CompanionConnectionWorkQueue.Overflow)?.reason, .invalidCost)
        }
        XCTAssertNoThrow(try queue.enqueue(cost: limit) {})
    }

    func testIncomingQueueRetainsItsSmallerLimits() throws {
        let queue = CompanionConnectionWorkQueue()
        defer { queue.cancel() }
        for _ in 0..<64 { try queue.enqueue(cost: 1) {} }
        XCTAssertThrowsError(try queue.enqueue(cost: 1) {}) { error in
            XCTAssertEqual((error as? CompanionConnectionWorkQueue.Overflow)?.reason, .itemCount)
        }
        queue.cancel()
        XCTAssertThrowsError(try queue.enqueue(cost: 8 * 1_024 * 1_024 + 1) {}) { error in
            XCTAssertEqual((error as? CompanionConnectionWorkQueue.Overflow)?.reason, .messageSize)
        }
    }

    func testBrowserQueueKeepsTerminalResponsiveAndBoundsPendingActions() async throws {
        let browser = CompanionConnectionWorkQueue(limits: .browser)
        let application = CompanionConnectionWorkQueue()
        let started = expectation(description: "browser snapshot suspended")
        let terminalRan = expectation(description: "terminal input progressed on the same peer")
        let browserFinished = expectation(description: "browser actions remained ordered")
        var releaseSnapshot: CheckedContinuation<Void, Never>?
        var order: [Int] = []
        try browser.enqueue(cost: 1) {
            order.append(0)
            started.fulfill()
            await withCheckedContinuation { releaseSnapshot = $0 }
        }
        await fulfillment(of: [started], timeout: 1)
        for index in 1...8 {
            try browser.enqueue(cost: 16 * 1024) {
                order.append(index)
                if index == 8 { browserFinished.fulfill() }
            }
        }
        XCTAssertThrowsError(try browser.enqueue(cost: 1) {}) { error in
            XCTAssertEqual((error as? CompanionConnectionWorkQueue.Overflow)?.reason, .itemCount)
        }
        try application.enqueue(cost: 1) { terminalRan.fulfill() }
        await fulfillment(of: [terminalRan], timeout: 1)
        XCTAssertEqual(order, [0], "A pending frame must not hold up terminal input")
        releaseSnapshot?.resume()
        await fulfillment(of: [browserFinished], timeout: 1)
        XCTAssertEqual(order, Array(0...8))
    }

    func testSlowPeerQueueDoesNotBlockAnotherPeerAndKeepsItsOwnOrder() async throws {
        let slow = CompanionConnectionWorkQueue()
        let fast = CompanionConnectionWorkQueue()
        let fastRan = expectation(description: "unrelated peer progressed")
        let slowFinished = expectation(description: "slow peer preserved order")
        var releaseSlow: CheckedContinuation<Void, Never>?
        var order: [Int] = []

        try slow.enqueue(cost: 1) {
            order.append(1)
            await withCheckedContinuation { releaseSlow = $0 }
        }
        try slow.enqueue(cost: 1) {
            order.append(2)
            slowFinished.fulfill()
        }
        try fast.enqueue(cost: 1) {
            fastRan.fulfill()
        }

        await fulfillment(of: [fastRan], timeout: 1)
        XCTAssertEqual(order, [1])
        releaseSlow?.resume()
        await fulfillment(of: [slowFinished], timeout: 1)
        XCTAssertEqual(order, [1, 2])
    }

    func testCloseConfirmationIsBoundToConnectionRuntimeTargetProcessesAndExpiry() throws {
        let registry = CompanionCloseConfirmationRegistry(lifetime: 10)
        let start = Date(timeIntervalSince1970: 100)
        let binding = CompanionCloseBinding(
            connectionID: UUID(), runtimeID: UUID(), operation: .tabClose,
            workspaceID: UUID(), groupID: UUID(), tabID: UUID(), sessionID: UUID()
        )
        let issued = registry.issue(
            binding: binding,
            processNames: ["vim", "make"],
            now: start
        )
        XCTAssertEqual(issued.processNames, ["make", "vim"])

        var wrongBinding = binding
        wrongBinding = CompanionCloseBinding(
            connectionID: UUID(), runtimeID: binding.runtimeID, operation: binding.operation,
            workspaceID: binding.workspaceID, groupID: binding.groupID,
            tabID: binding.tabID, sessionID: binding.sessionID
        )
        XCTAssertFalse(registry.consume(
            token: issued.confirmationToken,
            binding: wrongBinding,
            currentProcessNames: ["vim", "make"],
            now: start
        ))

        let changed = registry.issue(binding: binding, processNames: ["vim"], now: start)
        XCTAssertFalse(registry.consume(
            token: changed.confirmationToken,
            binding: binding,
            currentProcessNames: ["vim", "ssh"],
            now: start
        ))

        let expired = registry.issue(binding: binding, processNames: ["vim"], now: start)
        XCTAssertFalse(registry.consume(
            token: expired.confirmationToken,
            binding: binding,
            currentProcessNames: ["vim"],
            now: start.addingTimeInterval(11)
        ))

        let valid = registry.issue(binding: binding, processNames: ["vim"], now: start)
        XCTAssertTrue(registry.consume(
            token: valid.confirmationToken,
            binding: binding,
            currentProcessNames: ["vim"],
            now: start
        ))
    }

    func testRemoteClosePayloadDefaultsToUnconfirmed() throws {
        let payload = try JSONDecoder().decode(RemoteClosePayload.self, from: Data("{}".utf8))
        XCTAssertFalse(payload.confirmedActiveProcesses)
        XCTAssertNil(payload.confirmationToken)
    }

    func testFontSizePatchPreservesOtherWorkspaceOverridesAndResetIsExplicit() throws {
        let model = try model()
        let workspaceID = model.store.selectedWorkspaceID
        try model.store.updateWorkspaceSettings(workspaceID) { overrides in
            overrides.fontSize = 14
            overrides.terminalTheme = .solarizedDark
            overrides.shell = .custom(path: "/bin/bash")
            overrides.scrollbackLines = 4_321
        }
        var fontPatch = TerminalPreferencesOverrides()
        fontPatch.fontSize = 18

        _ = try model.performCompanionCommand(
            metadata: metadata(),
            command: CommandParameters(
                operation: .settingsUpdate,
                payload: try data(RemoteSettingsUpdatePayload(
                    scope: .workspace(workspaceID),
                    patch: fontPatch
                ))
            )
        )

        var updated = try XCTUnwrap(
            model.store.workspaces.first(where: { $0.id == workspaceID })?.settingsOverrides
        )
        XCTAssertEqual(updated.fontSize, 18)
        XCTAssertEqual(updated.terminalTheme, .solarizedDark)
        XCTAssertEqual(updated.shell, .custom(path: "/bin/bash"))
        XCTAssertEqual(updated.scrollbackLines, 4_321)

        var secondPatch = TerminalPreferencesOverrides()
        secondPatch.fontSize = 20
        _ = try model.performCompanionCommand(
            metadata: metadata(),
            command: CommandParameters(
                operation: .settingsUpdate,
                payload: try data(RemoteSettingsUpdatePayload(
                    scope: .workspace(workspaceID),
                    patch: secondPatch,
                    reset: [.shell]
                ))
            )
        )

        updated = try XCTUnwrap(
            model.store.workspaces.first(where: { $0.id == workspaceID })?.settingsOverrides
        )
        XCTAssertEqual(updated.fontSize, 20)
        XCTAssertNil(updated.shell)
        XCTAssertEqual(updated.terminalTheme, .solarizedDark)
        XCTAssertEqual(updated.scrollbackLines, 4_321)
    }

    func testRemoteWorkspaceMoveChangesFolderAndOrderWithoutChangingDesktopSelection() throws {
        let model = try model()
        let selectedID = model.store.selectedWorkspaceID
        let sourceFolderID = try model.store.createFolder(title: "Source")
        let destinationFolderID = try model.store.createFolder(title: "Destination")
        let movedID = try model.store.createWorkspace(
            title: "Moved",
            folderID: sourceFolderID,
            selectsCreatedWorkspace: false
        )
        let beforeID = try model.store.createWorkspace(
            title: "Before",
            folderID: destinationFolderID,
            selectsCreatedWorkspace: false
        )

        _ = try model.performCompanionCommand(
            metadata: metadata(workspaceID: movedID),
            command: CommandParameters(
                operation: .workspaceMove,
                payload: try data(RemoteWorkspaceMovePayload(
                    destinationFolderID: destinationFolderID,
                    beforeWorkspaceID: beforeID
                ))
            )
        )

        XCTAssertEqual(model.store.selectedWorkspaceID, selectedID)
        XCTAssertEqual(
            model.store.workspaces.first(where: { $0.id == movedID })?.folderID,
            destinationFolderID
        )
        let destinationIDs = model.store.workspaces
            .filter { $0.folderID == destinationFolderID }
            .map(\.id)
        XCTAssertEqual(destinationIDs, [movedID, beforeID])

        XCTAssertThrowsError(try model.performCompanionCommand(
            metadata: metadata(workspaceID: movedID),
            command: CommandParameters(
                operation: .workspaceMove,
                payload: try data(RemoteWorkspaceMovePayload(
                    destinationFolderID: nil,
                    beforeWorkspaceID: beforeID
                ))
            )
        )) { error in
            XCTAssertEqual(error as? CompanionCommandError, .wrongTarget)
        }
        XCTAssertEqual(
            model.store.workspaces.first(where: { $0.id == movedID })?.folderID,
            destinationFolderID
        )
    }
}
