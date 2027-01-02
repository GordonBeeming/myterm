import AuthenticationServices
import CryptoKit
import Foundation
import MyTermRemote
import Network
import Observation
import OSLog
import UIKit

/// Whether this device can reach the internet. The connection screens read it to say that the
/// device itself is offline, which the relay errors alone cannot show.
///
/// A network path only says the device joined a network. Wi-Fi without internet, or behind a
/// sign-in page, still has a path, so a connection that goes down is followed by a request to
/// Apple's connectivity page to tell "no internet" from "the relay or the Mac is down".
@MainActor @Observable
final class DeviceNetworkMonitor {
    static let shared = DeviceNetworkMonitor()

    private(set) var state = DeviceInternetState()
    var isOffline: Bool { state.isOffline }
    private let monitor = NWPathMonitor()
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = InternetProbe.timeout
        configuration.timeoutIntervalForResource = InternetProbe.timeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.state.pathChanged(satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.gordonbeeming.myterm.companion.network"))
    }

    /// The relay answered, so the internet works whatever an earlier check said.
    func relayAnswered() {
        state.relayReached()
    }

    /// Checks the internet after a connection went down. A failure inside the spacing interval
    /// gets one check when the interval ends, if the connection is still down then.
    func connectionWentDown(now: Date = Date()) {
        switch state.requestProbe(now: now) {
        case .start(let generation):
            probe(generation: generation)
        case .deferred(let until):
            Task { [weak self] in
                let delay = max(until.timeIntervalSinceNow, 0)
                try? await Task.sleep(for: .seconds(delay))
                guard let self, let generation = self.state.deferredProbeDue(now: Date()) else { return }
                self.probe(generation: generation)
            }
        case .none:
            break
        }
    }

    private func probe(generation: Int) {
        let session = session
        Task { [weak self] in
            var reached = false
            do {
                let (data, response) = try await session.data(from: InternetProbe.url)
                reached = InternetProbe.reachedInternet(data: data,
                                                        statusCode: (response as? HTTPURLResponse)?.statusCode)
            } catch {}
            self?.state.finishProbe(generation: generation, reachedInternet: reached)
        }
    }
}

/// The page Apple's own devices load to check for the internet. It is served over HTTPS, so a
/// sign-in page that intercepts it fails the check instead of passing it.
enum InternetProbe {
    static let url = URL(string: "https://www.apple.com/library/test/success.html")!
    static let timeout: TimeInterval = 5
    static let minimumInterval: TimeInterval = 10

    static func reachedInternet(data: Data?, statusCode: Int?) -> Bool {
        guard statusCode == 200, let data, let body = String(data: data, encoding: .utf8) else { return false }
        return body.contains("<BODY>Success</BODY>")
    }
}

/// What this device knows about its internet: whether it has a network path, and what the last
/// connectivity check said.
struct DeviceInternetState: Equatable, Sendable {
    enum ProbeRequest: Equatable, Sendable {
        case start(generation: Int)
        /// Too soon after the last check. One check is due at this time.
        case deferred(until: Date)
        case none
    }

    private(set) var hasNetworkPath = true
    private(set) var probeFailed = false
    private(set) var lastProbeStart: Date?
    /// Moves on whenever newer evidence arrives, so a check that started before it cannot undo it.
    private(set) var generation = 0
    /// Whether the last connection news was a failure the relay has not answered since.
    private(set) var connectionDown = false
    private(set) var deferredProbePending = false

    var isOffline: Bool { !hasNetworkPath || probeFailed }

    mutating func pathChanged(satisfied: Bool) {
        hasNetworkPath = satisfied
        probeFailed = false
        lastProbeStart = nil
        generation += 1
    }

    mutating func relayReached() {
        probeFailed = false
        connectionDown = false
        generation += 1
    }

    /// Without a path the answer is already known. Checks closer together than the interval are
    /// put off to its end, and only one is put off at a time.
    mutating func requestProbe(now: Date) -> ProbeRequest {
        connectionDown = true
        guard hasNetworkPath else { return .none }
        if let lastProbeStart {
            let due = lastProbeStart.addingTimeInterval(InternetProbe.minimumInterval)
            if now < due {
                guard !deferredProbePending else { return .none }
                deferredProbePending = true
                return .deferred(until: due)
            }
        }
        lastProbeStart = now
        return .start(generation: generation)
    }

    /// The generation for a put-off check, or nil when the relay answered or the path went away
    /// while it waited. The generation is taken now, so later evidence still wins over its result.
    mutating func deferredProbeDue(now: Date) -> Int? {
        deferredProbePending = false
        guard connectionDown, hasNetworkPath else { return nil }
        lastProbeStart = now
        return generation
    }

    mutating func finishProbe(generation: Int, reachedInternet: Bool) {
        guard generation == self.generation else { return }
        probeFailed = !reachedInternet
    }
}

enum BrowserAuthenticationError: String, Equatable, Error, LocalizedError, Sendable {
    case alreadyRunning = "already_running"
    case noPresentationWindow = "no_presentation_window"
    case missingCallback = "missing_callback"
    case couldNotStart = "could_not_start"

    var errorDescription: String? {
        switch self {
        case .alreadyRunning:
            "A sign-in page is already open. Complete or cancel it before trying again."
        case .noPresentationWindow:
            "MyTerm could not find the active app window for sign-in. Return to the app and try again."
        case .missingCallback:
            "The sign-in page closed without returning a response. Start pairing again."
        case .couldNotStart:
            "iOS could not open the sign-in page. Return to MyTerm and try again."
        }
    }
}

struct BrowserAuthenticationAttemptState {
    private(set) var activeID: UUID?

    mutating func begin() throws -> UUID {
        guard activeID == nil else { throw BrowserAuthenticationError.alreadyRunning }
        let id = UUID()
        activeID = id
        return id
    }

    mutating func complete(_ id: UUID) -> Bool {
        guard activeID == id else { return false }
        activeID = nil
        return true
    }
}

/// The records an earlier version kept for the Macs it paired with. They are only removed once
/// signing in to the account has worked.
struct LegacyPairingRecords: Sendable {
    static let storageKeys = ["saved-hosts-v1", "credential-references-v1"]
    let secrets: any SecretStore

    func exist() throws -> Bool { try secrets.read(account: Self.storageKeys[0]) != nil }

    func delete() throws {
        for key in Self.storageKeys { try secrets.delete(account: key) }
    }
}

struct NativeCompanionAccount: Codable, Hashable, Identifiable, Sendable {
    let relay: RelayEndpoint
    let accountID: UUID

    var id: String { "\(relay.canonicalOrigin)/\(accountID.uuidString.lowercased())" }
}

struct NativeCompanionEnrollment: Sendable {
    fileprivate let account: NativeCompanionAccount
    fileprivate let rendezvous: CloudflareApprovalRendezvous
    fileprivate let signingKey: Curve25519.Signing.PrivateKey
    fileprivate let agreementKey: P256.KeyAgreement.PrivateKey

    var requestID: String { rendezvous.rendezvousID }
    var approvalCode: String { rendezvous.approvalCode.digits }
}

actor NativeCompanionAccountCatalog {
    struct Record: Codable, Sendable {
        let account: NativeCompanionAccount
        let binding: EnrollmentAccountBinding
        let endpointPrivateKey: Data
        let directoryPrivateKey: Data
        let serverEndpointID: String
    }

    private let secrets: any SecretStore
    private let storageKey = "native-relay-accounts-v1"

    init(secrets: any SecretStore) { self.secrets = secrets }

    func records() throws -> [Record] {
        guard let data = try secrets.read(account: storageKey) else { return [] }
        return try JSONDecoder().decode([Record].self, from: data)
    }

    func save(_ record: Record) throws -> [NativeCompanionAccount] {
        var records = try records()
        records.removeAll { $0.account == record.account }
        records.append(record)
        try Task.checkCancellation()
        try secrets.write(try JSONEncoder().encode(records), account: storageKey)
        return records.map(\.account)
    }

    func remove(_ account: NativeCompanionAccount) throws -> [NativeCompanionAccount] {
        let remaining = try records().filter { $0.account != account }
        if remaining.isEmpty { try secrets.delete(account: storageKey) }
        else { try secrets.write(try JSONEncoder().encode(remaining), account: storageKey) }
        return remaining.map(\.account)
    }
}

@MainActor
@Observable
final class CompanionServices {
    private let secrets: any SecretStore
    private let accountCatalog: NativeCompanionAccountCatalog
    private let legacy: LegacyPairingRecords
    private let browserAuthentication = BrowserAuthenticationSession()
    private var loadTask: Task<Void, Never>?

    /// nil while signed out.
    private(set) var account: AccountModel?
    /// An earlier version's Mac pairing is on this device, which the sign-in screen explains.
    private(set) var hasLegacyPairing = false
    private(set) var isLoading = true
    var errorMessage: String?

    init(secrets: (any SecretStore)? = nil, account: AccountModel? = nil) {
        let secrets = secrets ?? (UITestConfiguration.isIsolated
            ? EphemeralSecretStore()
            : KeychainSecretStore(service: "\(AppConfiguration.bundleIdentifier).identity"))
        self.secrets = secrets
        accountCatalog = NativeCompanionAccountCatalog(secrets: secrets)
        legacy = LegacyPairingRecords(secrets: secrets)
        self.account = account
        if account != nil { isLoading = false }
    }

    func load() async {
        if !isLoading { return }
        if let loadTask {
            await loadTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performLoad()
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performLoad() async {
        defer { isLoading = false }
        if UITestConfiguration.isIsolated {
            if UITestConfiguration.showsAccountFixture {
                account = AccountUITestFixture.account(
                    demo: ProcessInfo.processInfo.arguments.contains("-MyTermUITestWorkspaceDemo"))
            }
            hasLegacyPairing = UITestConfiguration.showsUpgradeFixture
            return
        }
        do {
            if let record = try await accountCatalog.records().last {
                try await open(record)
            } else {
                hasLegacyPairing = try legacy.exist()
            }
        } catch {
            errorMessage = error.localizedDescription
            await DiagnosticsLog.shared.record(category: "account", "load failed",
                                               detail: error.localizedDescription)
        }
    }

    private func layoutCache(for accountID: UUID) throws -> URL {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        return directory.appendingPathComponent("account-layout-\(accountID.uuidString.lowercased()).bin")
    }

    /// Beside the layout cache: closed tabs' sessions that are not stopped yet.
    private func pendingStopsFile(for accountID: UUID) throws -> URL {
        try layoutCache(for: accountID).appendingPathExtension("stops")
    }

    private func membership(of record: NativeCompanionAccountCatalog.Record,
                            anchor: String) throws -> EnrollmentMembershipStore {
        try EnrollmentMembershipStore(secrets: secrets, binding: record.binding, pinnedAnchor: anchor)
    }

    private func approvingServer(of record: NativeCompanionAccountCatalog.Record,
                                 anchor: String) async throws -> AccountLayout.Server {
        let servers = try await membership(of: record, anchor: anchor).servers()
        for candidate in servers where candidate.membership == .canonical {
            guard try candidate.request.server.id == record.serverEndpointID else { continue }
            return AccountLayout.Server(
                id: record.serverEndpointID, name: candidate.request.name, platform: "",
                signingKey: try Self.signingKey(of: candidate.request.server))
        }
        throw RemoteError.wrongPeer
    }

    /// The layout writes keys as base64url. The enrollment identity only exposes its encoded form.
    private static func signingKey(of identity: EnrollmentSigningIdentity) throws -> String {
        let encoded = try JSONDecoder().decode(String.self, from: JSONEncoder().encode(identity))
        return encoded.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func open(_ record: NativeCompanionAccountCatalog.Record) async throws {
        let relayAccount = try CloudflareRelayAccount(id: record.account.accountID, anchor: record.binding.anchor)
        let endpointKey = try CloudflareRelayEndpointKey(rawRepresentation: record.endpointPrivateKey)
        let relay = CloudflareRelayClient(relay: record.account.relay)
        let keys = LayoutKeyStore(secrets: secrets, accountID: record.account.accountID)
        let reference = AccountModelReference()
        let store = AccountLayoutStore(account: relayAccount, endpointKey: endpointKey, relay: relay,
                                       key: { try keys.load() },
                                       cache: try layoutCache(for: record.account.accountID),
                                       keyForGeneration: { [reference] generation in
                                           await reference.model?.layoutKey(generation: generation)
                                       })
        let connection = AccountRelayConnection(account: relayAccount, endpointKey: endpointKey, relay: relay)
        let approving: AccountLayout.Server?
        do {
            approving = try await approvingServer(of: record, anchor: relayAccount.anchor)
        } catch {
            // The cached workspaces still name their servers, so this is not fatal.
            approving = nil
            await DiagnosticsLog.shared.record(category: "account", "approving server unknown",
                                               detail: error.localizedDescription)
        }
        let model = AccountModel(accountID: record.account.accountID,
                                 relayOrigin: record.account.relay.canonicalOrigin, approvingServer: approving,
                                 live: AccountModel.Live(store: store, connection: connection,
                                                         endpointKey: endpointKey, keys: keys,
                                                         anchor: record.binding.anchor, relay: record.account.relay),
                                 pendingStopsFile: try pendingStopsFile(for: record.account.accountID))
        reference.model = model
        account = model
        model.start()
    }

    // MARK: Signing in

    func beginNativeEnrollment(origin: String, deviceName: String = UIDevice.current.name) async throws -> NativeCompanionEnrollment {
        await DiagnosticsLog.shared.record(category: "signin", "started")
        let (client, session) = try await signInToWorker(origin: origin, deviceName: deviceName)
        let signingKey = Curve25519.Signing.PrivateKey()
        let agreementKey = P256.KeyAgreement.PrivateKey()
        let rendezvous = try CloudflareApprovalRendezvous(relay: client, applicant: session,
            signingKey: signingKey, agreementKey: agreementKey)
        try await rendezvous.publishApplicant()
        await DiagnosticsLog.shared.record(category: "signin", "waiting for approval")
        return NativeCompanionEnrollment(
            account: NativeCompanionAccount(relay: client.relay, accountID: session.accountId),
            rendezvous: rendezvous, signingKey: signingKey, agreementKey: agreementKey
        )
    }

    func finishNativeEnrollment(_ attempt: NativeCompanionEnrollment) async throws {
        let approved = try await attempt.rendezvous.authenticate()
        await DiagnosticsLog.shared.record(category: "signin", "approval code accepted")
        _ = try await attempt.rendezvous.completeAsApplicant(
            secrets: secrets, deviceName: await UIDevice.current.name
        ) { [self] binding, serverEndpointID in
            try Task.checkCancellation()
            guard binding.anchor == approved.accountAnchor, let serverEndpointID else { throw RemoteError.wrongPeer }
            try await saveNativeEnrollment(attempt, binding: binding, serverEndpointID: serverEndpointID)
        }
        guard let record = try await accountCatalog.records().first(where: { $0.account == attempt.account })
        else { throw RemoteError.invalidResponse }
        let previous = account
        // One relay socket per account: the old one goes before the new one opens.
        await previous?.close()
        try await open(record)
        if let previous, previous.accountID != record.account.accountID { await forget(previous) }
        await DiagnosticsLog.shared.record(category: "signin", "approved")
        do {
            try legacy.delete()
            hasLegacyPairing = false
        } catch {
            errorMessage = "Signed in, but the old Mac pairing could not be removed: \(error.localizedDescription)"
        }
    }

    private func saveNativeEnrollment(_ attempt: NativeCompanionEnrollment, binding: EnrollmentAccountBinding,
                                      serverEndpointID: String) async throws {
        let record = NativeCompanionAccountCatalog.Record(account: attempt.account, binding: binding,
            endpointPrivateKey: attempt.signingKey.rawRepresentation,
            directoryPrivateKey: attempt.agreementKey.rawRepresentation, serverEndpointID: serverEndpointID)
        _ = try await accountCatalog.save(record)
    }

    private func signInToWorker(origin: String, deviceName: String) async throws
        -> (CloudflareRelayClient, CloudflareRelayClient.Session) {
        guard let url = URL(string: origin.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw RemoteError.invalidEndpoint
        }
        let relay = try RelayEndpoint(url)
        let client = CloudflareRelayClient(relay: relay)
        guard try await client.supportsNativeRelay() else { throw RemoteError.unsupportedVersion }
        guard let redirect = URL(string: "\(AppConfiguration.urlScheme)://auth/callback") else {
            throw RemoteError.invalidCallback
        }
        let attempt = try SignInAttempt(relay: relay, redirectURI: redirect)
        let callback = try await browserAuthentication.authenticate(
            url: try attempt.loginURL(deviceName: deviceName, deviceKind: "client"),
            callbackScheme: AppConfiguration.urlScheme
        )
        let session = try await client.exchange(attempt: attempt, callback: callback)
        try Task.checkCancellation()
        return (client, session)
    }

    func cancelSignIn() {
        browserAuthentication.cancelActiveAttempt()
    }

    // MARK: Signing out

    /// Asked before leaving an account: true when changes made here could not be sent and would be lost.
    func hasUnsentChanges() async -> Bool { await account?.sendUnsentChanges() ?? false }

    /// Removes the account's keys, cached workspaces, drafts and browser data from this device.
    func signOut() async {
        guard let current = account else { return }
        account = nil
        current.browserSignIns?.signOut()
        await current.close()
        await forget(current)
        await DiagnosticsLog.shared.record(category: "account", "signed out")
    }

    private func forget(_ gone: AccountModel) async {
        gone.browserSignIns?.signOut()
        for server in gone.servers {
            TerminalDraftStore.shared.forget(gone.connectionID(forServer: server.id))
        }
        await BrowserProfileStores.shared.removeStoresForUnknownHosts(keeping: [])
        do {
            try LayoutKeyStore(secrets: secrets, accountID: gone.accountID).delete()
            let cache = try layoutCache(for: gone.accountID)
            if FileManager.default.fileExists(atPath: cache.path) {
                try FileManager.default.removeItem(at: cache)
            }
            let stops = try pendingStopsFile(for: gone.accountID)
            if FileManager.default.fileExists(atPath: stops.path) {
                try FileManager.default.removeItem(at: stops)
            }
            for record in try await accountCatalog.records() where record.account.accountID == gone.accountID {
                _ = try await accountCatalog.remove(record.account)
            }
        } catch {
            errorMessage = "Some account data could not be removed: \(error.localizedDescription)"
        }
    }
}

/// The store is made before the model that answers its requests for older keys.
@MainActor
private final class AccountModelReference {
    weak var model: AccountModel?
}

private final class EphemeralSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(account: String) throws -> Data? { lock.withLock { values[account] } }
    func write(_ data: Data, account: String) throws { lock.withLock { values[account] = data } }
    func delete(account: String) throws { _ = lock.withLock { values.removeValue(forKey: account) } }
}

@MainActor
private final class BrowserAuthenticationSession: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var anchor: ASPresentationAnchor?
    private var continuation: CheckedContinuation<URL, Error>?
    private var attempts = BrowserAuthenticationAttemptState()

    func authenticate(url: URL, callbackScheme: String) async throws -> URL {
        #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK && targetEnvironment(simulator)
        return try await TestRelayHook.callback(for: url)
        #endif
        let attemptID = try attempts.begin()
        guard let anchor = Self.presentationWindow() else {
            _ = attempts.complete(attemptID)
            throw BrowserAuthenticationError.noPresentationWindow
        }
        self.anchor = anchor
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    _ = attempts.complete(attemptID)
                    self.anchor = nil
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let session = ASWebAuthenticationSession(
                    url: url, callback: .customScheme(callbackScheme)
                ) { [weak self] callback, error in
                    Task { @MainActor in
                        guard let self else { return }
                        if let callback {
                            self.finish(attemptID, with: .success(callback))
                        } else {
                            self.finish(attemptID, with: .failure(
                                error ?? BrowserAuthenticationError.missingCallback
                            ))
                        }
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = true
                self.session = session
                guard session.start() else {
                    finish(attemptID, with: .failure(BrowserAuthenticationError.couldNotStart))
                    return
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(attemptID)
            }
        }
    }

    private func finish(_ id: UUID, with result: Result<URL, Error>) {
        guard attempts.complete(id) else { return }
        let continuation = continuation
        self.continuation = nil
        session = nil
        anchor = nil
        continuation?.resume(with: result)
    }

    private func cancel(_ id: UUID) {
        guard attempts.complete(id) else { return }
        let continuation = continuation
        let session = session
        self.continuation = nil
        self.session = nil
        anchor = nil
        session?.cancel()
        continuation?.resume(throwing: CancellationError())
    }

    func cancelActiveAttempt() {
        guard let id = attempts.activeID else { return }
        cancel(id)
    }

    private static func presentationWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        return scenes.lazy.compactMap { scene in
            scene.windows.first(where: \.isKeyWindow)
                ?? scene.windows.first(where: { !$0.isHidden && $0.windowLevel == .normal })
        }.first
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        guard let anchor else {
            preconditionFailure("Authentication started without a presentation window.")
        }
        return anchor
    }
}
