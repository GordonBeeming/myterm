import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTermCompanion

private final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

final class MachineNavigationTests: XCTestCase {
    @MainActor
    func testNativeDiscoveryRejectsASavedApprovalWithTheWrongEndpointAfterRelaunch() async throws {
        let secrets = InMemorySecretStore()
        let identity = Curve25519.Signing.PrivateKey()
        let authority = Curve25519.Signing.PrivateKey()
        let genesis = EnrollmentAccountGenesis(firstClient: EnrollmentSigningIdentity(identity.publicKey),
                                              authority: EnrollmentSigningIdentity(authority.publicKey))
        let binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: identity))
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay.example.com")))
        let account = NativeCompanionAccount(relay: relay, accountID: UUID())
        let catalog = NativeCompanionAccountCatalog(secrets: secrets)
        _ = try await catalog.save(.init(account: account, binding: binding,
            endpointPrivateKey: Curve25519.Signing.PrivateKey().rawRepresentation,
            directoryPrivateKey: P256.KeyAgreement.PrivateKey().rawRepresentation,
            serverEndpointID: String(repeating: "a", count: 64)))

        let relaunched = CompanionServices(secrets: secrets)
        do {
            _ = try await relaunched.discoverNativeServers(for: account)
            XCTFail("Discovery must require the approved endpoint key.")
        } catch RemoteError.wrongPeer {}

        let foreignAccount = NativeCompanionAccount(relay: relay, accountID: UUID())
        do {
            _ = try await relaunched.discoverNativeServers(for: foreignAccount)
            XCTFail("A saved approval must not authorize another account on the same relay.")
        } catch RemoteError.authenticationRequired {}
    }

    @MainActor
    func testRemovingTheOnlyPairingWhileItsConnectionIsPendingClearsTheSelection() async throws {
        let secrets = InMemorySecretStore()
        let host = try host(named: "Only Mac")
        let catalog = HostCatalog(secrets: secrets)
        try await catalog.save(host, worker: WorkerHostRoute(anchor: "", endpointPrivateKey: Data(),
                                                             serverSigningKey: Data()))
        let services = CompanionServices(secrets: secrets)
        await services.load()
        XCTAssertEqual(services.savedHosts, [host])

        let scene = SceneModel()
        scene.selectedConnectionID = host.connectionID
        await scene.disconnect(ifConnectedTo: host.connectionID)
        await services.remove(host)

        XCTAssertNil(scene.selectedConnectionID)
        XCTAssertTrue(services.savedHosts.isEmpty)
        let relaunched = CompanionServices(secrets: secrets)
        await relaunched.load()
        XCTAssertFalse(relaunched.isLoading)
        XCTAssertTrue(relaunched.savedHosts.isEmpty)
    }

    func testSavingAndRemovingAWorkerRoutePreservesExistingGoPairing() async throws {
        let secrets = InMemorySecretStore()
        let legacy = try host(named: "Legacy Mac")
        let worker = try host(named: "Worker Mac")
        try secrets.write(try JSONEncoder().encode([legacy]), account: "saved-hosts-v1")

        let catalog = HostCatalog(secrets: secrets)
        let legacyRecords = try await catalog.load()
        XCTAssertEqual(legacyRecords.map(\.host), [legacy])
        XCTAssertNil(legacyRecords.first?.worker)

        let privateKey = Curve25519.Signing.PrivateKey()
        let server = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
        let anchor = String(repeating: "a", count: 64)
        try await catalog.save(worker, worker: WorkerHostRoute(
            anchor: anchor, endpointPrivateKey: privateKey.rawRepresentation, serverSigningKey: server
        ))

        let restoredCatalog = HostCatalog(secrets: secrets)
        let workerRoute = try await restoredCatalog.workerRoute(for: worker)
        XCTAssertEqual(workerRoute?.anchor, anchor)
        XCTAssertEqual(workerRoute?.endpointPrivateKey, privateKey.rawRepresentation)
        XCTAssertEqual(workerRoute?.serverSigningKey, server)
        let legacyDecoderInput = try XCTUnwrap(secrets.read(account: "saved-hosts-v1"))
        XCTAssertEqual(try JSONDecoder().decode([SavedHostDescriptor].self, from: legacyDecoderInput), [legacy, worker])

        try await restoredCatalog.remove(worker)
        let remaining = try await restoredCatalog.load()
        XCTAssertEqual(remaining.map(\.host), [legacy])
        XCTAssertNil(remaining.first?.worker)
    }

    func testOneReachableStarredMacIsOpenedWithoutAsking() throws {
        let starred = try host(named: "blastoise")
        let other = try host(named: "pikachu")

        let choice = MachineAutoSelection.choice(
            hosts: [starred, other],
            statuses: [starred.connectionID: .online, other.connectionID: .disconnected],
            isStarred: { $0 == starred.connectionID }
        )

        XCTAssertEqual(choice, .select(starred.connectionID))
    }

    func testOneReachableMacThatIsNotStarredOpensWithoutAsking() throws {
        let only = try host(named: "blastoise")

        let choice = MachineAutoSelection.choice(
            hosts: [only],
            statuses: [only.connectionID: .online],
            isStarred: { _ in false }
        )

        XCTAssertEqual(choice, .select(only.connectionID))
    }

    func testTwoReachableMacsShowTheListEvenWhenOneIsStarred() throws {
        let starred = try host(named: "blastoise")
        let other = try host(named: "pikachu")

        let choice = MachineAutoSelection.choice(
            hosts: [starred, other],
            statuses: [starred.connectionID: .online, other.connectionID: .online],
            isStarred: { $0 == starred.connectionID }
        )

        XCTAssertEqual(choice, .showTheList)
    }

    func testSingleMacOpensBeforeItsStatusIsKnown() throws {
        let only = try host(named: "blastoise")

        let choice = MachineAutoSelection.choice(
            hosts: [only],
            statuses: [:],
            isStarred: { _ in false }
        )

        XCTAssertEqual(choice, .select(only.connectionID))
    }

    func testOneReachableUnstarredMacAmongSeveralStillShowsTheList() throws {
        let reachable = try host(named: "blastoise")
        let offline = try host(named: "pikachu")

        let choice = MachineAutoSelection.choice(
            hosts: [reachable, offline],
            statuses: [reachable.connectionID: .online, offline.connectionID: .disconnected],
            isStarred: { _ in false }
        )

        XCTAssertEqual(choice, .showTheList)
    }

    func testWaitsWhileAnotherMacIsStillBeingProbed() throws {
        let starred = try host(named: "blastoise")
        let slow = try host(named: "pikachu")

        let choice = MachineAutoSelection.choice(
            hosts: [starred, slow],
            statuses: [starred.connectionID: .online, slow.connectionID: .connecting],
            isStarred: { $0 == starred.connectionID }
        )

        XCTAssertEqual(choice, .waiting,
                       "One host online while another is mid-probe is not one host reachable")
    }

    func testWaitsWhenAMacHasNoStatusYet() throws {
        let starred = try host(named: "blastoise")
        let unprobed = try host(named: "pikachu")

        let choice = MachineAutoSelection.choice(
            hosts: [starred, unprobed],
            statuses: [starred.connectionID: .online],
            isStarred: { _ in true }
        )

        XCTAssertEqual(choice, .waiting)
    }

    func testNoPairedMacsShowsTheList() {
        XCTAssertEqual(MachineAutoSelection.choice(hosts: [], statuses: [:], isStarred: { _ in true }),
                       .showTheList)
    }

    func testTheSameMacOnTwoRelaysIsTwoCandidates() throws {
        let hostID = UUID()
        let accountID = UUID()
        let prod = try host(named: "blastoise", relay: "https://relay.example.test",
                            accountID: accountID, hostID: hostID)
        let dev = try host(named: "blastoise", relay: "https://relay-dev.example.test",
                           accountID: accountID, hostID: hostID)

        let choice = MachineAutoSelection.choice(
            hosts: [prod, dev],
            statuses: [prod.connectionID: .online, dev.connectionID: .online],
            isStarred: { $0 == prod.connectionID }
        )

        XCTAssertEqual(choice, .showTheList,
                       "Dev and prod on one machine are two reachable Macs, not one")
    }

    // MARK: - What the list shows

    func testServerPickerShowsOriginalNamesWhenAliasesCollideOnTheSameRelay() throws {
        let office = try host(named: "Office Mac")
        let home = try host(named: "Home Mac")
        let pairings = [office, home]

        XCTAssertEqual(office.serverPickerTitle(displayName: "Work", matching: pairings),
                       "Work · https://relay.example.test · Office Mac")
        XCTAssertEqual(home.serverPickerTitle(displayName: "Work", matching: pairings),
                       "Work · https://relay.example.test · Home Mac")
    }

    func testServerPickerDistinguishesIdenticalNamesAndHostIDsAcrossAccounts() throws {
        let hostID = UUID()
        let first = try host(named: "Mac", hostID: hostID)
        let second = try host(named: "Mac", hostID: hostID)
        let pairings = [first, second]

        let titles = pairings.map { $0.serverPickerTitle(displayName: "Mac", matching: pairings) }
        XCTAssertEqual(Set(titles).count, 2)
        XCTAssertTrue(titles[0].hasSuffix(first.accountID.uuidString))
        XCTAssertTrue(titles[1].hasSuffix(second.accountID.uuidString))
    }

    @MainActor
    func testServicesPublishAnAliasSoTheListRedraws() throws {
        let suiteName = "MachineNavigationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let services = CompanionServices(
            secrets: InMemorySecretStore(),
            machinePreferences: MachinePreferencesStore(defaults: defaults)
        )
        let mac = try host(named: "blastoise")

        XCTAssertEqual(services.displayName(for: mac), "blastoise")

        XCTAssertTrue(services.setAlias("blastoise · prod", for: mac.connectionID))

        XCTAssertEqual(services.displayName(for: mac), "blastoise · prod",
                       "The observed snapshot has to move, or a rename never reaches the list")
        XCTAssertFalse(services.isStarred(mac.connectionID))
        services.setStarred(true, for: mac.connectionID)
        XCTAssertTrue(services.isStarred(mac.connectionID))
    }

    @MainActor
    func testServicesRejectAnOverLongAliasAndKeepTheOldOne() throws {
        let suiteName = "MachineNavigationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let services = CompanionServices(
            secrets: InMemorySecretStore(),
            machinePreferences: MachinePreferencesStore(defaults: defaults)
        )
        let mac = try host(named: "blastoise")
        services.setAlias("prod", for: mac.connectionID)

        let overLong = String(repeating: "a", count: MachinePreferencesStore.aliasByteLimit + 1)
        XCTAssertFalse(services.setAlias(overLong, for: mac.connectionID))

        XCTAssertEqual(services.displayName(for: mac), "prod")
    }

    // MARK: - Workspace

    func testOpensTheRememberedWorkspaceWhereTheListsStayOnScreen() {
        let workspaces = [workspace("myterm"), workspace("xylem"), workspace("sink")]

        let chosen = WorkspaceAutoSelection.choice(workspaces: workspaces, current: nil,
                                                   remembered: workspaces[2].id.rawValue,
                                                   opensWithoutAsking: true)

        XCTAssertEqual(chosen, workspaces[2].id.rawValue)
    }

    func testOpensTheFirstWorkspaceWithNothingRemembered() {
        let workspaces = [workspace("myterm"), workspace("xylem")]

        XCTAssertEqual(WorkspaceAutoSelection.choice(workspaces: workspaces, current: nil,
                                                     remembered: nil, opensWithoutAsking: true),
                       workspaces[0].id.rawValue)
    }

    func testStopsAtTheWorkspaceListOnANarrowLayout() {
        let workspaces = [workspace("myterm"), workspace("xylem")]

        let chosen = WorkspaceAutoSelection.choice(workspaces: workspaces, current: nil,
                                                   remembered: workspaces[1].id.rawValue,
                                                   opensWithoutAsking: false)

        XCTAssertNil(chosen,
                     "Opening a workspace there is a push into its terminal, which leaves no sign of which Mac you are on")
    }

    func testFallsBackWhenTheRememberedWorkspaceIsGoneFromTheMac() {
        let workspaces = [workspace("myterm"), workspace("xylem")]

        let chosen = WorkspaceAutoSelection.choice(workspaces: workspaces, current: nil,
                                                   remembered: UUID(), opensWithoutAsking: true)

        XCTAssertEqual(chosen, workspaces[0].id.rawValue,
                       "A workspace deleted on the Mac must not leave the detail column empty")
    }

    func testLeavesAWorkspaceTheUserIsAlreadyOnAlone() {
        let workspaces = [workspace("myterm"), workspace("xylem")]

        for opensWithoutAsking in [true, false] {
            let chosen = WorkspaceAutoSelection.choice(workspaces: workspaces,
                                                       current: workspaces[1].id.rawValue,
                                                       remembered: workspaces[0].id.rawValue,
                                                       opensWithoutAsking: opensWithoutAsking)

            XCTAssertEqual(chosen, workspaces[1].id.rawValue,
                           "What the user is looking at outranks what was remembered")
        }
    }

    func testReplacesASelectionTheMacHasClosedOnEveryLayout() {
        let workspaces = [workspace("myterm"), workspace("xylem")]

        for opensWithoutAsking in [true, false] {
            let chosen = WorkspaceAutoSelection.choice(workspaces: workspaces, current: UUID(),
                                                       remembered: workspaces[1].id.rawValue,
                                                       opensWithoutAsking: opensWithoutAsking)

            XCTAssertEqual(chosen, workspaces[1].id.rawValue,
                           "Being held in a workspace the Mac has closed is worse than being moved")
        }
    }

    func testChoosesNothingWhenTheMacHasNoWorkspaces() {
        XCTAssertNil(WorkspaceAutoSelection.choice(workspaces: [], current: UUID(),
                                                   remembered: UUID(), opensWithoutAsking: true))
    }

    // MARK: - Fixtures

    private func host(named name: String,
                      relay: String = "https://relay.example.test",
                      accountID: UUID = UUID(),
                      hostID: UUID = UUID()) throws -> SavedHostDescriptor {
        let endpoint = try RelayEndpoint(XCTUnwrap(URL(string: relay)))
        let agreement = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let signing = P256.Signing.PrivateKey().publicKey.x963Representation
        return try SavedHostDescriptor(relay: endpoint, accountID: accountID,
                                       clientDeviceID: UUID(), hostID: hostID, name: name,
                                       pinnedPublicKey: agreement,
                                       notificationSigningPublicKey: signing)
    }

    private func workspace(_ title: String) -> RemoteWorkspaceItem {
        RemoteWorkspaceItem(id: WorkspaceID(), title: title, folderID: nil, isPinned: false,
                            color: nil, emoji: nil, groups: [])
    }
}
