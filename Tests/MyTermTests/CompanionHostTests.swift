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
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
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
}
