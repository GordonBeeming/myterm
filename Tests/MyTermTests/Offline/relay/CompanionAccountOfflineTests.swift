import AuthenticationServices
import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTerm

/// Answers the server's account commands as a server in the given state would.
private final class ScriptedServerCommands: ServerAccountCommanding, @unchecked Sendable {
    private let lock = NSLock()
    private var state: String
    private var run: [String] = []

    init(state: String) { self.state = state }

    var commands: [String] { lock.withLock { run.filter { $0 != "devices" } } }

    func run(_ command: String, arguments: [String], input: Data?, timeout: Duration) async throws -> Data {
        lock.withLock {
            run.append(command)
            if command == "join-account" { state = "ready" }
        }
        switch command {
        case "status": return Data(#"{"state":"\#(lock.withLock { state })"}"#.utf8)
        case "devices": return Data(#"{"devices":[]}"#.utf8)
        default: return Data(#"{"state":"ready","serverEndpointID":"second","signingKey":"key"}"#.utf8)
        }
    }
}

private final class TestSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]
    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

/// Records what the app asks of the relay and answers that it is unavailable.
private final class RecordingRelayProtocol: URLProtocol, @unchecked Sendable {
    final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ url: URL) { lock.withLock { values.append(url.absoluteString) } }
        func paths(to relay: RelayEndpoint) -> [String] {
            lock.withLock { values.filter { $0.hasPrefix(relay.canonicalOrigin) } }
        }
    }

    static let requests = Requests()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        if let url = request.url { Self.requests.add(url) }
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
    }
    override func stopLoading() {}
}

/// What the app does as a member of the account: staying signed in, connecting and disconnecting.
@MainActor
final class CompanionAccountOfflineTests: XCTestCase {
    private var directories: [URL] = []
    private var suites: [String] = []
    private var hosts: [CompanionHostModel] = []

    override func tearDown() async throws {
        hosts.forEach { $0.cancelSignIn(); $0.disconnect() }
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        for directory in directories { try FileManager.default.removeItem(at: directory) }
    }

    func testDisconnectStopsTheWorkspaceSyncAndConnectingStartsItAgain() async throws {
        let fixture = try fixture()
        try await fixture.linkAsSecondMac()
        let host = fixture.makeHost()
        host.startIfEnabled()
        try await wait { fixture.app.accountWorkspaces != nil }
        let workspaces = fixture.app.workspaces.map(\.id)

        host.disconnect()
        XCTAssertNil(fixture.app.accountWorkspaces)
        XCTAssertEqual(host.status, .disconnected)
        XCTAssertEqual(fixture.app.workspaces.map(\.id), workspaces, "The workspaces stay on this Mac")

        host.connect()
        try await wait { fixture.app.accountWorkspaces != nil }
        XCTAssertEqual(fixture.app.workspaces.map(\.id), workspaces)
    }

    func testAPairingFromTheOldPhoneRouteOpensNothing() async throws {
        let fixture = try fixture()
        try fixture.configuration.saveAuthReference(CompanionAuthReference(
            relay: fixture.relay, accountID: UUID(), deviceID: UUID()))
        fixture.configuration.relayText = fixture.relay.canonicalOrigin
        fixture.configuration.connectionEnabled = true
        let host = fixture.makeHost()

        host.startIfEnabled()
        try await wait { host.status == .signedOut }

        XCTAssertTrue(host.requiresRelayEnrollment)
        // By this test's own relay: an earlier test's connection may still be trying its one.
        XCTAssertEqual(RecordingRelayProtocol.requests.paths(to: fixture.relay), [])
        XCTAssertNil(fixture.app.accountWorkspaces)
    }

    func testALaunchNeverOpensABrowserToFinishASecondMacsServer() async throws {
        let fixture = try fixture(serverState: "enrolling")
        try await fixture.linkAsSecondMac()
        let host = fixture.makeHost()
        host.startIfEnabled()
        try await wait { fixture.app.serverAccount?.enrollment == .needsJoin }

        XCTAssertEqual(fixture.commands.commands, ["status"])
        XCTAssertTrue(host.isJoinedMac)
        XCTAssertEqual(host.approverName, "Studio Mac")
        XCTAssertNil(host.deploymentAccountReference, "A joined Mac holds no authority")

        host.finishJoining()
        try await wait { fixture.app.accountWorkspaces != nil }
        XCTAssertEqual(fixture.commands.commands.filter { $0 == "join-account" }.count, 1)
    }

    func testMissingSavedLinkAsksForSignInWithoutOpeningTheBrowser() async throws {
        let fixture = try fixture()
        try fixture.configuration.saveAuthReference(CompanionAuthReference(
            relay: fixture.relay, accountID: UUID(), deviceID: UUID(), usesWorker: true))
        fixture.configuration.relayText = fixture.relay.canonicalOrigin
        fixture.configuration.connectionEnabled = true
        let host = fixture.makeHost()

        host.startIfEnabled()
        try await wait { host.status == .signInRequired(.credentialsUnavailable) }

        XCTAssertTrue(host.needsSignIn)
        XCTAssertEqual(fixture.app.errorDescription, CompanionSignInRequirement.credentialsUnavailable.message)
        XCTAssertEqual(fixture.browserStarts.count, 0)
    }

    // MARK: -

    @MainActor
    private struct Fixture {
        let app: AppModel
        let relay: RelayEndpoint
        let secrets: TestSecrets
        let defaults: UserDefaults
        let configuration: CompanionConfigurationStore
        let commands: ScriptedServerCommands
        let browserStarts: BrowserStarts
        let makeHost: @MainActor () -> CompanionHostModel

        /// What an approval by another Mac leaves behind.
        func linkAsSecondMac() async throws {
            let accountID = UUID()
            let links = CompanionWorkerLinkStore(secrets: secrets,
                authorityDirectory: app.companionWorkerAuthorityDirectory)
            try await links.saveJoined(relay: relay, accountID: accountID, anchor: String(repeating: "a", count: 64),
                signingKey: .init(), agreementKey: .init(), approverName: "Studio Mac")
            try configuration.saveAuthReference(CompanionAuthReference(
                relay: relay, accountID: accountID, deviceID: UUID(), usesWorker: true))
            configuration.relayText = relay.canonicalOrigin
            configuration.connectionEnabled = true
        }
    }

    private func fixture(serverState: String = "ready") throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: "account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directories.append(directory)
        let suite = "account-tests.\(UUID().uuidString)"
        suites.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let app = try AppModel(channel: .development, applicationSupportDirectory: directory, terminalEngine: nil,
                               startsTerminalProcesses: false, browserLauncherURL: nil)
        let commands = ScriptedServerCommands(state: serverState)
        app.serverAccount = ServerAccountController(commands: commands,
            accountDirectory: directory.appending(path: "server-account"))
        let secrets = TestSecrets()
        let browserStarts = BrowserStarts()
        let authentication = CompanionAuthenticationSession(prepareCallback: { _ in }) { url, _, _ in
            browserStarts.count += 1
            return UnstartableBrowserSession()
        }
        let relay = try RelayEndpoint(XCTUnwrap(URL(string: "https://relay-\(UUID().uuidString.lowercased()).example.test")))
        let makeHost: @MainActor () -> CompanionHostModel = { [weak self] in
            let host = CompanionHostModel(appModel: app, channel: .development, storageNamespace: "account",
                sleep: { _ in try await Task.sleep(for: .seconds(3_600)) }, secrets: secrets,
                authenticationSession: authentication, defaults: defaults,
                makeWorkerClient: { endpoint in
                    let session = URLSessionConfiguration.ephemeral
                    session.protocolClasses = [RecordingRelayProtocol.self]
                    return CloudflareRelayClient(relay: endpoint, session: URLSession(configuration: session))
                },
                authorityExecutable: { URL(fileURLWithPath: "/usr/bin/false") })
            self?.hosts.append(host)
            return host
        }
        let configuration = CompanionConfigurationStore(channel: .development, namespace: "account", defaults: defaults)
        return Fixture(app: app, relay: relay, secrets: secrets, defaults: defaults, configuration: configuration,
                       commands: commands, browserStarts: browserStarts, makeHost: makeHost)
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The condition was not met")
    }

    private final class BrowserStarts { var count = 0 }

    private final class UnstartableBrowserSession: CompanionBrowserSession {
        weak var presentationContextProvider: (any ASWebAuthenticationPresentationContextProviding)?
        var prefersEphemeralWebBrowserSession = false
        func start() -> Bool { false }
        func cancel() {}
    }
}
