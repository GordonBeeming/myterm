import CryptoKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermRemote
import Observation
import OSLog

enum CompanionConnectionStatus: Equatable {
    case notConfigured
    case signedOut
    case signInRequired(CompanionSignInRequirement)
    case disconnected
    case connecting
    case connected
    case failed(String)
}

enum CompanionSignInRequirement: Equatable {
    case credentialsUnavailable
    case authorizationRejected

    var message: String {
        switch self {
        case .credentialsUnavailable:
            "Your saved relay sign-in is unavailable. Check this app's access in Keychain Access before signing in again in Companion settings."
        case .authorizationRejected:
            "Your relay sign-in could not be renewed. Sign in again in Companion settings to reconnect."
        }
    }
}

/// This Mac's place in the account: signing in, becoming a member, and staying connected.
///
/// Nothing connects to this app. Phones and other computers reach this Mac's server; the app is a
/// client of the account like any other device.
@MainActor
@Observable
final class CompanionHostModel {
    private enum SignInStage: String {
        case setupLink = "setup_link"
        case relayEndpoint = "relay_endpoint"
        case callbackConfiguration = "callback_configuration"
        case authorizationURL = "authorization_url"
        case browserSession = "browser_session"
        case callbackValidation = "callback_validation"
        case tokenExchange = "token_exchange"
        case connection = "connection"

        var description: String {
            switch self {
            case .setupLink: "reading the setup link"
            case .relayEndpoint: "checking the relay address"
            case .callbackConfiguration: "preparing the app callback"
            case .authorizationURL: "preparing the sign-in page"
            case .browserSession: "opening the sign-in page"
            case .callbackValidation: "checking the browser response"
            case .tokenExchange: "finishing sign-in with the relay"
            case .connection: "joining the account"
            }
        }
    }

    private weak var appModel: AppModel?
    let channel: MyTermChannel
    private let configuration: CompanionConfigurationStore
    private let secrets: any SecretStore
    private let workerLinkStore: CompanionWorkerLinkStore
    private let authenticationSession: CompanionAuthenticationSession
    private let reconnectPolicy: CompanionReconnectPolicy
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let jitter: @Sendable () -> Double
    private let makeWorkerClient: @Sendable (RelayEndpoint) -> CloudflareRelayClient
    private let authorityExecutable: @MainActor () -> URL?
    private let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "companion-host")
    @ObservationIgnored private var link: CompanionWorkerLink?
    @ObservationIgnored private var connectionFence = CompanionConnectionFence()
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var reconnectAttempt = 0
    /// The last the account connection said, which a sync already running does not repeat.
    @ObservationIgnored private var accountState: AccountRelayConnection.State?
    /// Where this Mac keeps its connection log, so Settings can offer to open it.
    private(set) var diagnosticsDirectory: URL?

    var relayText: String
    private(set) var status: CompanionConnectionStatus
    private(set) var requiresRelayEnrollment = false
    private(set) var hasLinkedRelay: Bool
    /// This Mac's app, waiting for a machine on the account to approve it.
    private(set) var approvalRequest: AccountApprovalRequest?
    /// Set on a Mac that joined an account another machine holds.
    private(set) var isJoinedMac = false
    /// The server that approves devices for a joined Mac.
    private(set) var approverName: String?

    init(
        appModel: AppModel,
        channel: MyTermChannel,
        storageNamespace: String,
        reconnectPolicy: CompanionReconnectPolicy = CompanionReconnectPolicy(),
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        secrets injectedSecrets: (any SecretStore)? = nil,
        authenticationSession: CompanionAuthenticationSession? = nil,
        defaults: UserDefaults = .standard,
        makeWorkerClient: @escaping @Sendable (RelayEndpoint) -> CloudflareRelayClient = {
            CloudflareRelayClient(relay: $0)
        },
        authorityExecutable: @escaping @MainActor () -> URL? = CompanionHostModel.bundledServer
    ) {
        self.appModel = appModel
        self.channel = channel
        self.reconnectPolicy = reconnectPolicy
        self.sleep = sleep
        self.jitter = jitter
        self.makeWorkerClient = makeWorkerClient
        self.authorityExecutable = authorityExecutable
        connectionLogDefaults = defaults
        #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
        self.authenticationSession = authenticationSession ?? TestRelayHook.authenticationSession()
        #else
        self.authenticationSession = authenticationSession ?? CompanionAuthenticationSession()
        #endif
        configuration = CompanionConfigurationStore(
            channel: channel,
            namespace: storageNamespace,
            defaults: defaults
        )
        let savedReference = try? configuration.loadAuthReference()
        let savedRelay = savedReference?.usesWorker == true
            ? savedReference?.relay.canonicalOrigin ?? configuration.relayText : configuration.relayText
        relayText = savedRelay
        let linkedRelay = savedReference != nil
        hasLinkedRelay = linkedRelay
        status = savedRelay.isEmpty ? .notConfigured : linkedRelay ? .disconnected : .signedOut
        let service = "\(channel.bundleIdentifier).companion.\(storageNamespace)"
        let secrets = injectedSecrets ?? KeychainSecretStore(
            service: service, authenticationUI: Self.credentialAuthenticationUI(for: channel))
        self.secrets = secrets
        workerLinkStore = CompanionWorkerLinkStore(secrets: secrets,
            authorityDirectory: appModel.companionWorkerAuthorityDirectory)
        let diagnosticsFolder = appModel.companionDiagnosticsDirectory
        diagnosticsDirectory = diagnosticsFolder
        let ownLog = diagnosticsFolder.appending(path: "mac-connection.log", directoryHint: .notDirectory)
        Task {
            await CompanionConnectionLog.shared.configure(fileURL: ownLog)
            // Read when it is applied rather than captured now: the Settings toggle can turn
            // collection off while this is still waiting, and a stale capture would turn it back on.
            await CompanionConnectionLog.shared.setEnabled(
                defaults.bool(forKey: Self.collectConnectionLogKey))
        }
    }

    static func bundledServer() -> URL? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        LocalRustWorkspaceTerminalEngine.bundledExecutable
        #else
        nil
        #endif
    }

    /// Off by default, like the companion's own collection: this records connection lifecycle, and
    /// nobody should be paying for it until something needs explaining.
    static let collectConnectionLogKey = "collectCompanionConnectionLog"
    let connectionLogDefaults: UserDefaults

    private(set) var isSigningIn = false
    private var signInTask: Task<Void, Never>?
    private var signInAttemptID: UUID?
    private var signInRecovery: (reason: CompanionSignInRequirement, connectionEnabled: Bool)?
    private var keepsCurrentRelayDuringSignIn = false
    private(set) var signInNotice: String?

    var serverAccount: ServerAccountController? { appModel?.serverAccount }

    func signIn(relayAddress: String? = nil, bootstrapURLText: String? = nil,
                registerWorkerAccount: Bool = false) {
        guard !isSigningIn, status != .connecting else { return }
        if case .signInRequired(let reason) = status {
            signInRecovery = (reason, configuration.connectionEnabled)
        } else {
            signInRecovery = nil
        }
        keepsCurrentRelayDuringSignIn = (hasLinkedRelay || status == .connected)
            && (relayAddress != nil || bootstrapURLText != nil)
        if !keepsCurrentRelayDuringSignIn { disconnect() }
        if let recovery = signInRecovery { configuration.connectionEnabled = recovery.connectionEnabled }
        isSigningIn = true
        let id = UUID()
        signInAttemptID = id
        signInTask = Task {
            defer {
                if signInAttemptID == id {
                    isSigningIn = false
                    approvalRequest = nil
                    signInTask = nil
                    signInAttemptID = nil
                    signInRecovery = nil
                    keepsCurrentRelayDuringSignIn = false
                }
            }
            await runSignIn(relayAddress: relayAddress, bootstrapURLText: bootstrapURLText,
                            registerWorkerAccount: registerWorkerAccount)
        }
    }

    func cancelSignIn() {
        guard isSigningIn else { return }
        let recovery = signInRecovery
        signInAttemptID = nil
        signInTask?.cancel()
        signInTask = nil
        authenticationSession.cancel()
        isSigningIn = false
        approvalRequest = nil
        if !keepsCurrentRelayDuringSignIn { disconnect() }
        if let recovery {
            configuration.connectionEnabled = recovery.connectionEnabled
            status = .signInRequired(recovery.reason)
        }
        signInRecovery = nil
        keepsCurrentRelayDuringSignIn = false
    }

    func connect() {
        if needsSignIn {
            signIn()
            return
        }
        configuration.connectionEnabled = true
        reconnectAttempt = 0
        connectSaved(allowSignIn: true)
    }

    /// Finishes adding this Mac's server, which may open the browser.
    func finishJoining() {
        guard let link, link.isJoined else { return }
        configuration.connectionEnabled = true
        start(link, session: nil, interactive: true)
    }

    var needsSignIn: Bool {
        if case .signInRequired = status { return true }
        return status == .signedOut
    }

    func startIfEnabled() {
        guard configuration.connectionEnabled, !relayText.isEmpty else { return }
        connectSaved()
    }

    var isLinkedToBetaRelay: Bool {
        hasLinkedRelay && (try? configuredEndpoint())?.hostedRelay == .beta
    }

    /// Ends this app's part in the account until it is connected again. The workspaces stay, and
    /// the server goes on serving.
    func disconnect() {
        configuration.connectionEnabled = false
        connectionFence.invalidate()
        connectTask?.cancel()
        connectTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        serverAccount?.cancel()
        appModel?.stopAccountWorkspaces()
        accountState = nil
        link = nil
        status = .disconnected
    }

    // MARK: Deployment credentials

    var deploymentAccountReference: CompanionAuthReference? {
        guard hasLinkedRelay, !isJoinedMac, authorityExecutable() != nil,
              let reference = try? configuration.loadAuthReference(), reference.usesWorker == true else { return nil }
        return reference
    }

    func deploymentCredentials(for reference: CompanionAuthReference) async throws -> DeploymentCredentialAccount {
        let executable = try deploymentAuthority(for: reference)
        return try await workerLinkStore.deploymentCredentials(
            relay: reference.relay, accountID: reference.accountID, executable: executable
        )
    }

    func exportDeploymentCredential(
        for reference: CompanionAuthReference, lifetimeSeconds: Int64, destination: URL
    ) async throws -> ServerEnrollmentCredential {
        let executable = try deploymentAuthority(for: reference)
        return try await workerLinkStore.exportDeploymentCredential(
            relay: reference.relay, accountID: reference.accountID, executable: executable,
            lifetimeSeconds: lifetimeSeconds, destination: destination
        )
    }

    func revokeDeploymentCredential(_ credentialID: String, for reference: CompanionAuthReference) async throws {
        let executable = try deploymentAuthority(for: reference)
        try await workerLinkStore.revokeDeploymentCredential(
            credentialID, relay: reference.relay, accountID: reference.accountID, executable: executable
        )
    }

    private func deploymentAuthority(for reference: CompanionAuthReference) throws -> URL {
        guard deploymentAccountReference == reference else { throw RemoteError.authenticationRequired }
        guard let executable = authorityExecutable() else { throw AccountEnrollmentError.localAuthorityFailed }
        return executable
    }

    // MARK: Signing in

    private func runSignIn(relayAddress: String?, bootstrapURLText: String?,
                           registerWorkerAccount: Bool) async {
        var stage = SignInStage.setupLink
        var callbackFailure: AuthorizationCallbackValidationFailure?
        do {
            try Task.checkCancellation()
            let enrollment = try bootstrapURLText.flatMap { raw in
                raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? nil : try Self.parseBootstrapLink(raw)
            }
            stage = .relayEndpoint
            let endpoint = try enrollment?.endpoint ?? configuredEndpoint(address: relayAddress)
            if let message = CompanionRelayChoice.unavailableMessage(for: endpoint, channel: channel,
                                                                     release: Bundle.main.releaseChannel) {
                if keepsCurrentRelayDuringSignIn { presentSignInNotice(message) }
                else { status = .failed(message) }
                return
            }
            let client = makeWorkerClient(endpoint)
            guard try await client.supportsNativeRelay(), let executable = authorityExecutable() else {
                throw RemoteError.unsupportedVersion
            }
            try Task.checkCancellation()
            let redirectScheme = channel.authenticationCallbackScheme
            stage = .callbackConfiguration
            let redirect = try validatedURL("\(redirectScheme)://companion-auth/callback")
            let attempt = try SignInAttempt(relay: endpoint, redirectURI: redirect)
            let macName = DeviceName.current ?? channel.displayName
            stage = .authorizationURL
            let authorizationURL: URL
            if let enrollment {
                authorizationURL = try attempt.registrationURL(
                    bootstrapToken: enrollment.token,
                    deviceName: macName,
                    deviceKind: "host"
                )
            } else if registerWorkerAccount {
                let login = try attempt.loginURL(deviceName: macName, deviceKind: "host")
                guard var registration = URLComponents(url: login, resolvingAgainstBaseURL: false) else {
                    throw RemoteError.invalidEndpoint
                }
                registration.path = "/auth/register"
                guard let url = registration.url else { throw RemoteError.invalidEndpoint }
                authorizationURL = url
            } else {
                authorizationURL = try attempt.loginURL(deviceName: macName, deviceKind: "host")
            }
            stage = .browserSession
            let callback = try await authenticationSession.authenticate(
                url: authorizationURL,
                callbackScheme: redirectScheme,
                attempt: attempt
            )
            try Task.checkCancellation()
            stage = .callbackValidation
            if let failure = attempt.callbackValidationFailure(from: callback) {
                callbackFailure = failure
                throw RemoteError.invalidCallback
            }
            stage = .tokenExchange
            let session = try await client.exchange(attempt: attempt, callback: callback)
            try Task.checkCancellation()
            stage = .connection
            let membership = AccountMembership(links: workerLinkStore, secrets: secrets, client: client,
                                               authorityExecutable: executable, macName: macName)
            let joined = try await membership.link(signedIn: session) { [weak self] request in
                await self?.show(request)
            }
            try Task.checkCancellation()
            approvalRequest = nil
            let handover = try session.serverHandover()
            if keepsCurrentRelayDuringSignIn { disconnect() }
            try configuration.saveAuthReference(CompanionAuthReference(
                relay: endpoint, accountID: session.accountId, deviceID: UUID(), usesWorker: true))
            configuration.relayText = endpoint.canonicalOrigin
            relayText = endpoint.canonicalOrigin
            configuration.connectionEnabled = true
            hasLinkedRelay = true
            requiresRelayEnrollment = false
            signInRecovery = nil
            reconnectAttempt = 0
            clearSignInNotice()
            start(joined, session: handover, interactive: true)
        } catch {
            guard !Task.isCancelled else { return }
            let reason = callbackFailure?.rawValue ?? Self.sanitizedSignInReason(error)
            logger.error("Companion sign-in failed at \(stage.rawValue, privacy: .public): \(reason, privacy: .public)")
            let message = Self.signInFailureDescription(
                error: error, stage: stage, callbackFailure: callbackFailure
            )
            if let recovery = signInRecovery {
                configuration.connectionEnabled = recovery.connectionEnabled
                status = .signInRequired(recovery.reason)
                presentSignInNotice(message)
            } else if keepsCurrentRelayDuringSignIn {
                presentSignInNotice(message)
            } else {
                status = .failed(message)
            }
        }
    }

    private func show(_ request: AccountApprovalRequest) {
        approvalRequest = request
    }

    // MARK: Connecting

    static func credentialAuthenticationUI(for channel: MyTermChannel) -> KeychainAuthenticationUI {
        channel == .development ? .fail : .allow
    }

    private func connectSaved(allowSignIn: Bool = false) {
        guard connectTask == nil else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        let generation = connectionFence.begin()
        status = .connecting
        connectTask = Task { [weak self] in
            await self?.loadAndStart(generation: generation, allowSignIn: allowSignIn)
            guard let self, self.connectionFence.accepts(generation) else { return }
            self.connectTask = nil
        }
    }

    private func loadAndStart(generation: UUID, allowSignIn: Bool) async {
        do {
            let endpoint = try configuredEndpoint()
            if let message = CompanionRelayChoice.unavailableMessage(for: endpoint, channel: channel,
                                                                     release: Bundle.main.releaseChannel) {
                status = .failed(message)
                return
            }
            let reference: CompanionAuthReference?
            do { reference = try configuration.loadAuthReference() }
            catch let error as RemoteError where error == .invalidResponse || error == .wrongPeer {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            guard let reference, reference.relay == endpoint else {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            // Saved by a version that connected phones straight to this app, which nothing does now.
            guard reference.usesWorker == true else {
                requiresRelayEnrollment = true
                status = .signedOut
                return
            }
            guard let saved = try await workerLinkStore.load(relay: endpoint, accountID: reference.accountID),
                  saved.anchor != nil else {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            guard connectionFence.accepts(generation) else { return }
            start(saved, session: nil, interactive: false)
        } catch {
            guard connectionFence.accepts(generation) else { return }
            if error is KeychainError || error is KeychainInteractionPolicyError {
                logger.error("Companion credentials unavailable: \(error.localizedDescription, privacy: .public)")
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            failed(error.localizedDescription, generation: generation)
        }
    }

    /// Brings up this Mac's server in the account, then the app's own connection to it.
    private func start(_ link: CompanionWorkerLink, session: Data?, interactive: Bool) {
        let generation = connectionFence.begin()
        connectTask = nil
        self.link = link
        isJoinedMac = link.isJoined
        approverName = link.approverName
        status = .connecting
        guard let server = serverAccount, let anchor = link.anchor else {
            status = .failed("This build of MyTerm has no server to add to the account.")
            return
        }
        let relay = makeWorkerClient(link.relay)
        let macName = DeviceName.current ?? channel.displayName
        let accountID = link.accountID.uuidString.lowercased()
        server.onFailure = { [weak self] reason in self?.failed(reason, generation: generation) }
        server.onNeedsJoin = { [weak self] in
            guard let self, self.connectionFence.accepts(generation) else { return }
            self.status = .failed("This Mac's server has not joined the account yet.")
        }
        // Asked only once the server is on its way, so that one still ready for a previous account
        // is not taken for this one's.
        let whenReady = { [weak self] in
            server.whenReady { serverEndpointID, signingKey in
                guard let self, self.connectionFence.accepts(generation) else { return }
                self.startWorkspaces(link: link, relay: relay, serverEndpointID: serverEndpointID,
                                     signingKey: signingKey, name: macName, generation: generation)
            }
        }
        if link.isJoined {
            server.join(ServerAccountJoin(
                relayURL: link.relay.canonicalOrigin, accountID: accountID,
                name: AccountMembership.name(macName, part: "server"), session: session, interactive: interactive))
            whenReady()
        } else {
            Task { [weak self, workerLinkStore] in
                let directory = await workerLinkStore.authorityStateDirectory(relay: link.relay,
                                                                              accountID: link.accountID)
                guard let self, self.connectionFence.accepts(generation) else { return }
                server.enroll(ServerAccountAdoption(
                    relayURL: link.relay.canonicalOrigin, accountID: accountID, anchor: anchor,
                    authorityDirectory: directory.path, founderSeed: link.approverSeed.base64URL, name: macName))
                whenReady()
            }
        }
    }

    private func startWorkspaces(link: CompanionWorkerLink, relay: CloudflareRelayClient, serverEndpointID: String,
                                 signingKey: String, name: String, generation: UUID) {
        guard let appModel else { return }
        do {
            try appModel.startAccountWorkspaces(
                account: link.account, endpointKey: link.approverRoute, relay: relay,
                server: .init(id: serverEndpointID, name: name, signingKey: signingKey),
                connectionState: { [weak self] state in
                    self?.accountState = state
                    self?.accountConnectionChanged(state)
                })
            if let accountState { accountConnectionChanged(accountState) }
        } catch {
            logger.error("Workspaces could not start syncing: \(error.localizedDescription, privacy: .public)")
            failed(error.localizedDescription, generation: generation)
        }
    }

    private func accountConnectionChanged(_ state: AccountRelayConnection.State) {
        guard configuration.connectionEnabled else { return }
        switch state {
        case .idle:
            return
        case .connecting:
            status = .connecting
        case .connected:
            reconnectAttempt = 0
            status = .connected
            clearSignInNotice()
            Task { await CompanionConnectionLog.shared.record(category: "connection", "connected") }
        case .offline(let reason):
            // The connection goes on retrying by itself.
            status = .failed(reason)
            Task { await CompanionConnectionLog.shared.record(category: "connection", "offline", detail: reason) }
        case .signedOut:
            guard let generation = connectionFence.generation else { return }
            requireSignIn(.authorizationRejected, generation: generation)
        }
    }

    private func failed(_ reason: String, generation: UUID) {
        guard connectionFence.accepts(generation) else { return }
        status = .failed(reason)
        scheduleReconnect()
    }

    private func requireSignIn(_ reason: CompanionSignInRequirement, generation: UUID, allowSignIn: Bool = false) {
        guard connectionFence.accepts(generation) else { return }
        let connectionEnabled = configuration.connectionEnabled
        disconnect()
        // Keep the user's connection preference so the next launch can explain the
        // missing sign-in too. This attempt ends without scheduling another retry.
        configuration.connectionEnabled = connectionEnabled
        status = .signInRequired(reason)
        presentSignInNotice(reason.message)
        if allowSignIn { signIn() }
    }

    private func presentSignInNotice(_ message: String) {
        signInNotice = message
        appModel?.errorDescription = message
    }

    private func clearSignInNotice() {
        if appModel?.errorDescription == signInNotice { appModel?.errorDescription = nil }
        signInNotice = nil
    }

    private func scheduleReconnect() {
        guard configuration.connectionEnabled, reconnectTask == nil else { return }
        let delay = reconnectPolicy.delay(attempt: reconnectAttempt, jitter: jitter())
        reconnectAttempt = min(reconnectAttempt + 1, reconnectPolicy.maximumExponent)
        let attempt = reconnectAttempt
        Task { await CompanionConnectionLog.shared.record(
            category: "connection", "reconnecting", detail: "attempt=\(attempt) in=\(delay)") }
        reconnectTask = Task { [weak self, sleep] in
            do { try await sleep(delay) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.reconnectTask = nil
            self.connectSaved()
        }
    }

    // MARK: Relay addresses

    private func configuredEndpoint(address: String? = nil) throws -> RelayEndpoint {
        let trimmed = (address ?? relayText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw RemoteError.invalidEndpoint }
        return try RelayEndpoint(url)
    }

    func updateRelayFromBootstrapLink(_ raw: String) {
        guard let enrollment = try? Self.parseBootstrapLink(raw) else { return }
        relayText = enrollment.endpoint.canonicalOrigin
    }

    static func parseBootstrapLink(_ raw: String) throws -> (endpoint: RelayEndpoint, token: String) {
        guard var origin = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              origin.path == "/auth/register",
              let fragment = origin.fragment,
              let components = URLComponents(string: "?\(fragment)"),
              let items = components.queryItems,
              items.filter({ ["bootstrap_token", "enrollment_token", "invitation"].contains($0.name) }).count == 1,
              let token = items.first(where: { ["bootstrap_token", "enrollment_token", "invitation"].contains($0.name) })?.value,
              !token.isEmpty else {
            throw RemoteError.invalidMessage
        }
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        guard let url = origin.url else { throw RemoteError.invalidEndpoint }
        return (try RelayEndpoint(url), token)
    }

    private func validatedURL(_ value: String) throws -> URL {
        guard let url = URL(string: value) else { throw RemoteError.invalidCallback }
        return url
    }

    private static func signInFailureDescription(
        error: Error,
        stage: SignInStage,
        callbackFailure: AuthorizationCallbackValidationFailure?
    ) -> String {
        if let callbackFailure {
            return "The browser response was rejected because \(callbackFailure.userDescription). Start a new sign-in attempt."
        }
        return "Sign-in failed while \(stage.description): \(error.localizedDescription)"
    }

    private static func sanitizedSignInReason(_ error: Error) -> String {
        guard let remote = error as? RemoteError else {
            let value = error as NSError
            return "\(value.domain)#\(value.code)"
        }
        return switch remote {
        case .invalidEndpoint: "invalid_endpoint"
        case .invalidMessage: "invalid_message"
        case .unsupportedVersion: "unsupported_version"
        case .messageTooLarge: "message_too_large"
        case .wrongPeer: "wrong_peer"
        case .replayedMessage: "replayed_message"
        case .sequenceExhausted: "sequence_exhausted"
        case .expiredPairing: "expired_pairing"
        case .unknownPairing: "unknown_pairing"
        case .invalidCallback: "invalid_callback"
        case .authenticationRequired: "authentication_required"
        case .authenticationRevoked: "authentication_revoked"
        case .disconnected: "disconnected"
        case .connectionInUse: "connection_in_use"
        case .sessionUnavailable: "session_unavailable"
        case .terminalOutputBehind: "terminal_output_behind"
        case .offline: "offline"
        case .timedOut: "timed_out"
        case .unsafeRedirect: "unsafe_redirect"
        case .invalidResponse: "invalid_response"
        case .checkpointIncomplete: "checkpoint_incomplete"
        case .checkpointExpired: "checkpoint_expired"
        case .controlDenied: "control_denied"
        case .server(let status): "server_http_\(status)"
        }
    }
}

private extension AuthorizationCallbackValidationFailure {
    var userDescription: String {
        switch self {
        case .tooLarge: "it was too large"
        case .malformedURL: "its URL was malformed"
        case .redirectMismatch: "it returned to a different app address"
        case .unexpectedAuthority: "it contained an unexpected authority"
        case .fragmentPresent: "it contained an unexpected fragment"
        case .missingQuery: "it did not contain response parameters"
        case .errorResponse: "the relay returned an authentication error"
        case .invalidStateCount: "its state parameter was missing or repeated"
        case .invalidCodeCount: "its authorization code was missing or repeated"
        case .stateMismatch: "it belonged to a different sign-in attempt"
        case .invalidCode: "its authorization code was invalid"
        }
    }
}
