import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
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

struct CompanionPairingPrompt: Identifiable, Equatable {
    let id: UUID
    let deviceName: String
}

struct CompanionRemoteController: Identifiable, Equatable {
    let sessionID: TerminalSessionID
    let deviceName: String
    var id: TerminalSessionID { sessionID }
}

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
        case persistence = "persistence"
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
            case .persistence: "saving the linked relay"
            case .connection: "connecting to the relay"
            }
        }
    }

    private struct SessionRoute: Equatable {
        let workspaceID: WorkspaceID
        let groupID: TabGroupID
        let tabID: TabID
    }

    @MainActor
    private final class PeerConnection {
        let connectionID: UUID
        let peer: PairedPeer
        var helloChannel: SecureRelayChannel
        let helloEpoch: UUID
        let clientHello: HelloParameters
        let hostHello: HelloParameters
        var applicationChannel: SecureRelayChannel?
        let browserSessions = CompanionBrowserSessions()
        var attachedSessions: Set<TerminalSessionID> = []
        var attachingSessions: [TerminalSessionID: [TerminalRemoteOutput]] = [:]
        var attachingOverflow: Set<TerminalSessionID> = []
        let outboundQueue = CompanionConnectionWorkQueue(limits: .outbound)
        var conversationTunnel: CompanionConversationTunnel?
        /// Which tab list this peer was last sent, so its positions are read against that one.
        var sawConversationTabs = false
        var attachTasks: [UUID: Task<Void, Never>] = [:]
        /// The newest attach, which the next one waits for.
        var attachTail: Task<Void, Never>?
        var supportsConversations: Bool {
            clientHello.capabilities.contains(ConversationTunnelParameters.capability)
        }

        init(connectionID: UUID, peer: PairedPeer, helloChannel: SecureRelayChannel, helloEpoch: UUID,
             clientHello: HelloParameters, hostHello: HelloParameters) {
            self.connectionID = connectionID
            self.peer = peer
            self.helloChannel = helloChannel
            self.helloEpoch = helloEpoch
            self.clientHello = clientHello
            self.hostHello = hostHello
        }
    }

    private struct RetiredControl {
        let sessionID: TerminalSessionID
        let connectionID: UUID
        let leaseID: UUID
    }
    private enum ControlPacketError: Error { case retiredLease }
    private var retiredControls: [RetiredControl] = []
    private(set) var locallyPausedSessions: Set<TerminalSessionID> = []

    private weak var appModel: AppModel?
    let channel: MyTermChannel
    private let configuration: CompanionConfigurationStore
    private let secrets: any SecretStore
    private let identityStore: CompanionHostIdentityStore
    private let workerLinkStore: CompanionWorkerLinkStore
    private let tokenStore: TokenStore
    private let notificationGrantStore: CompanionNotificationGrantStore
    private let pushJournalStore: CompanionPushJournalStore
    private let authenticationSession: CompanionAuthenticationSession
    private let runtimeID = UUID()
    private let reconnectPolicy: CompanionReconnectPolicy
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let jitter: @Sendable () -> Double
    private let now: @Sendable () -> Date
    private let pairingRotation: CompanionPairingRotation
    private let makeWorkerClient: @Sendable (RelayEndpoint) -> CloudflareRelayClient
    private let makeHTTPClient: @Sendable (RelayEndpoint) -> RelayHTTPClient
    private let makeTransport: @Sendable (RelayEndpoint, UUID, RelayRole) -> RelayWebSocketClient
    private var identity: CompanionHostIdentity?
    private var tokenManager: RelayTokenManager?
    private var reauthenticationTask: Task<Void, Never>?
    /// The Mac's half of the connection had no record of why it dropped, so a report could
    /// only ever describe one end of the problem.
    private static let connectionLogger = Logger(subsystem: "com.gordonbeeming.myterm",
                                                 category: "companion-transport")
    /// Where diagnostics a companion uploads are filed. Absent until the app model supplies the
    /// support directory, which is also what keeps this out of the way in tests.
    private var diagnosticsStore: CompanionDiagnosticsStore?
    /// Where uploads are filed, so Settings can offer to open it.
    private(set) var diagnosticsDirectory: URL?
    private var httpClient: RelayHTTPClient?
    private var transport: (any CompanionRelayTransport)?
    private var workerLink: CompanionWorkerLink?
    private var workerPairing: (ticket: PairingTicket, endpointID: String)?
    private var workerPairingExpiry: Task<Void, Never>?
    private var workerApprovalID: UUID?
    /// Long enough to collapse an agent's burst of activity reports, short enough that a change
    /// still reads as immediate on the phone.
    static let snapshotCoalescingWindow: Duration = .milliseconds(150)
    @ObservationIgnored private var snapshotBroadcastTask: Task<Void, Never>?
    private var transportTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    /// When the relay says it will expire this connection. It moves only when the relay
    /// acknowledges a refresh, so it is what the next refresh is scheduled against. The local
    /// token's expiry is no use for that: refreshing advances it whether or not the relay accepted
    /// the new token, and scheduling against it after a refusal sleeps straight through the expiry
    /// the relay is actually holding.
    private var relayAcknowledgedExpiry: Date?
    private var connectionFence = CompanionConnectionFence()
    private var pairingRegistry: PairingRegistry?
    private var activeTicket: PairingTicket?
    private var isPairingModeActive = false
    private var pairingModeID: UUID?
    private var peersByConnection: [UUID: PeerConnection] = [:]
    private var workQueues: [UUID: CompanionConnectionWorkQueue] = [:]
    private var approvalContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var pairingApprovalConnectionID: UUID?
    private var pairingApprovalGeneration: UUID?
    private var leases: [TerminalSessionID: ControllerLeaseState] = [:]
    private var routesBySession: [TerminalSessionID: SessionRoute] = [:]
    private var leaseExpiryTasks: [TerminalSessionID: Task<Void, Never>] = [:]
    private var workspaceRevision: UInt64 = 0
    private var endedSessions: Set<TerminalSessionID> = []
    private var notificationGrants: [UUID: NotificationGrantRegistration] = [:]
    private let imageAssembler = CompanionImageAssembler()
    private let closeConfirmations = CompanionCloseConfirmationRegistry()
    private let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "companion-host")

    var relayText: String
    private(set) var status: CompanionConnectionStatus
    private(set) var requiresRelayEnrollment = false
    private(set) var hasLinkedRelay: Bool
    private(set) var usesWorkerRelay: Bool
    private(set) var isApprovingWorkerDevice = false
    private(set) var workerApproval: String?
    private(set) var workerApprovalQRCode: NSImage?
    private(set) var workerApprovalError: String?
    private(set) var pairedDeviceError: String?
    private(set) var pairedPeers: [PairedPeer] = []
    private(set) var pairingQRCode: NSImage?
    private(set) var pairingRefreshesAt: Date?
    private(set) var pairingExpiresAt: Date?
    private(set) var pendingPairing: CompanionPairingPrompt?
    private(set) var remoteControllers: [CompanionRemoteController] = []

    init(
        appModel: AppModel,
        channel: MyTermChannel,
        storageNamespace: String,
        reconnectPolicy: CompanionReconnectPolicy = CompanionReconnectPolicy(),
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) },
        now: @escaping @Sendable () -> Date = Date.init,
        pairingSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        secrets injectedSecrets: (any SecretStore)? = nil,
        authenticationSession: CompanionAuthenticationSession? = nil,
        defaults: UserDefaults = .standard,
        makeWorkerClient: @escaping @Sendable (RelayEndpoint) -> CloudflareRelayClient = {
            CloudflareRelayClient(relay: $0)
        },
        makeHTTPClient: @escaping @Sendable (RelayEndpoint) -> RelayHTTPClient = {
            RelayHTTPClient(endpoint: $0)
        },
        makeTransport: @escaping @Sendable (RelayEndpoint, UUID, RelayRole) -> RelayWebSocketClient = {
            RelayWebSocketClient(endpoint: $0, hostID: $1, role: $2)
        }
    ) {
        self.appModel = appModel
        self.channel = channel
        self.reconnectPolicy = reconnectPolicy
        self.sleep = sleep
        self.jitter = jitter
        self.now = now
        pairingRotation = CompanionPairingRotation(sleep: pairingSleep)
        self.makeWorkerClient = makeWorkerClient
        self.makeHTTPClient = makeHTTPClient
        self.makeTransport = makeTransport
        connectionLogDefaults = defaults
        self.authenticationSession = authenticationSession ?? CompanionAuthenticationSession()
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
        usesWorkerRelay = savedReference?.usesWorker == true
        status = savedRelay.isEmpty ? .notConfigured : linkedRelay ? .disconnected : .signedOut
        let service = "\(channel.bundleIdentifier).companion.\(storageNamespace)"
        let secrets = injectedSecrets ?? KeychainSecretStore(
            service: service, authenticationUI: Self.credentialAuthenticationUI(for: channel))
        self.secrets = secrets
        identityStore = CompanionHostIdentityStore(secrets: secrets)
        workerLinkStore = CompanionWorkerLinkStore(secrets: secrets,
            authorityDirectory: appModel.companionWorkerAuthorityDirectory)
        tokenStore = TokenStore(secrets: secrets)
        notificationGrantStore = CompanionNotificationGrantStore(secrets: secrets)
        let diagnosticsFolder = appModel.companionDiagnosticsDirectory
        diagnosticsDirectory = diagnosticsFolder
        diagnosticsStore = CompanionDiagnosticsStore(directory: diagnosticsFolder)
        pushJournalStore = CompanionPushJournalStore(secrets: secrets)
        // Filed beside what the phones send, so one folder holds both ends of a connection.
        let ownLog = diagnosticsFolder.appending(path: "mac-connection.log", directoryHint: .notDirectory)
        Task {
            await CompanionConnectionLog.shared.configure(fileURL: ownLog)
            // Read when it is applied rather than captured now: the Settings toggle can turn
            // collection off while this is still waiting, and a stale capture would turn it back on.
            await CompanionConnectionLog.shared.setEnabled(
                defaults.bool(forKey: Self.collectConnectionLogKey))
        }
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

    func signIn(relayAddress: String? = nil, bootstrapURLText: String? = nil,
                discoverProtocol: Bool = false, registerWorkerAccount: Bool = false) {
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
                    signInTask = nil
                    signInAttemptID = nil
                    signInRecovery = nil
                    keepsCurrentRelayDuringSignIn = false
                }
            }
            await runSignIn(relayAddress: relayAddress, bootstrapURLText: bootstrapURLText,
                            discoverProtocol: discoverProtocol, registerWorkerAccount: registerWorkerAccount)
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
        reconnectTask?.cancel()
        reconnectTask = nil
        Task { await connectConfiguredRelay(allowSignIn: true) }
    }

    var needsSignIn: Bool {
        if case .signInRequired = status { return true }
        return status == .signedOut
    }

    func startIfEnabled() {
        guard configuration.connectionEnabled, !relayText.isEmpty else { return }
        Task { await connectConfiguredRelay() }
    }

    var isLinkedToBetaRelay: Bool {
        hasLinkedRelay && (try? configuredEndpoint())?.hostedRelay == .beta
    }

    func disconnect() {
        cancelPairing()
        configuration.connectionEnabled = false
        connectionFence.invalidate()
        reconnectTask?.cancel()
        reconnectTask = nil
        transportTask?.cancel()
        transportTask = nil
        reauthenticationTask?.cancel()
        reauthenticationTask = nil
        if let transport { Task { await transport.disconnect() } }
        transport = nil
        workerLink = nil
        pairedDeviceError = nil
        tokenManager = nil
        httpClient = nil
        relayAcknowledgedExpiry = nil
        clearConnectedPeers()
        status = .disconnected
    }

    func beginPairing() {
        guard !usesWorkerRelay, !isPairingModeActive else { return }
        isPairingModeActive = true
        pairingModeID = UUID()
        Task { await createPairingTicket() }
    }

    func installAuthenticatedSessionForTesting(_ record: TokenRecord) async throws {
        relayText = record.relay.canonicalOrigin
        configuration.relayText = relayText
        try configuration.saveAuthReference(
            CompanionAuthReference(
                relay: record.relay,
                accountID: record.accountID,
                deviceID: record.deviceID
            )
        )
        hasLinkedRelay = true
        try await tokenStore.save(record)
        configuration.connectionEnabled = true
    }

    var deploymentAccountReference: CompanionAuthReference? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard hasLinkedRelay, usesWorkerRelay, LocalRustWorkspaceTerminalEngine.bundledExecutable != nil,
              let reference = try? configuration.loadAuthReference(), reference.usesWorker == true else { return nil }
        return reference
        #else
        return nil
        #endif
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
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if let executable = LocalRustWorkspaceTerminalEngine.bundledExecutable { return executable }
        #endif
        throw AccountEnrollmentError.localAuthorityFailed
    }

    func hostIdentityForTesting() async throws -> CompanionHostIdentity {
        try await identityStore.loadOrCreate()
    }

    func beginPairingForTesting() async throws -> PairingTicket {
        isPairingModeActive = true
        pairingModeID = UUID()
        return try await makePairingTicket()
    }

    func configurePairingForTesting(endpoint: RelayEndpoint) async throws {
        configuration.relayText = endpoint.canonicalOrigin
        try configuration.saveAuthReference(CompanionAuthReference(
            relay: endpoint,
            accountID: UUID(),
            deviceID: UUID()
        ))
        let identity = try await identityStore.loadOrCreate()
        self.identity = identity
        pairingRegistry = PairingRegistry()
        status = .connected
    }

    var activePairingTicketForTesting: PairingTicket? { activeTicket }
    var isPairingRotationScheduledForTesting: Bool { pairingRotation.isScheduled }

    func suspendPairingForApprovalTesting() {
        suspendPairingDisplayForApproval()
    }

    func resumePairingAfterAttemptForTesting() async {
        await resumePairingModeAfterAttempt()
    }

    func disconnectTransportForTesting() async {
        await transport?.disconnect()
    }

    func cancelPairing() {
        isPairingModeActive = false
        pairingModeID = nil
        pairingRotation.cancel()
        workerPairingExpiry?.cancel()
        workerPairingExpiry = nil
        workerApprovalID = nil
        workerApproval = nil
        workerApprovalQRCode = nil
        workerApprovalError = nil
        let ticketID = activeTicket?.ticketID ?? workerPairing?.ticket.ticketID
        if let endpointID = workerPairing?.endpointID, let link = workerLink {
            Task { await revokeIncompleteWorkerPairing(endpointID, link: link) }
        }
        activeTicket = nil
        workerPairing = nil
        pairingQRCode = nil
        pairingRefreshesAt = nil
        pairingExpiresAt = nil
        cancelPendingPairingApproval()
        if let ticketID, let registry = pairingRegistry {
            Task { await registry.cancel(ticketID: ticketID) }
        }
    }

    func approveNativeDevice(requestID: String, code: EndpointApprovalCode, serverDirectory: URL) async throws {
        guard let reference = deploymentAccountReference, let link = workerLink,
              link.relay == reference.relay, link.accountID == reference.accountID else {
            throw RemoteError.authenticationRequired
        }
        let executable = try deploymentAuthority(for: reference)
        try await workerLinkStore.approveNativeDevice(link, client: makeWorkerClient(link.relay),
            executable: executable, requestID: requestID, code: code, serverDirectory: serverDirectory)
    }

    func approveWorkerDevice(requestCode: String) {
        guard status == .connected, let link = workerLink, let identity, let registry = pairingRegistry,
              !isApprovingWorkerDevice, workerPairing == nil, let generation = connectionFence.generation else { return }
        let approvalID = UUID()
        workerApprovalID = approvalID
        isApprovingWorkerDevice = true
        workerApprovalError = nil
        Task { [self] in
            defer {
                isApprovingWorkerDevice = false
                if workerApprovalID == approvalID {
                    workerApprovalID = nil
                }
            }
            var issuedTicket: PairingTicket?
            var admittingEndpointID: String?
            do {
                let request = try RelayAdmissionRequest(code: requestCode)
                let endpoint = link.relay
                let account = try link.account
                try request.verify(relay: endpoint, accountID: account.id, now: now())
                guard !pairedPeers.contains(where: { $0.workerEndpointID == request.endpointID }) else {
                    throw RemoteError.replayedMessage
                }
                let standard = request.signingKey.replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/")
                guard let publicKey = Data(base64Encoded: standard + "=") else { throw RemoteError.invalidMessage }
                admittingEndpointID = request.endpointID
                let route = try await makeWorkerClient(endpoint).admit(
                    account: account, approvingKey: link.approverRoute,
                    endpointPublicKey: publicKey, kind: .client, relayEnabled: true
                )
                try requireConnectionGeneration(generation)
                guard workerApprovalID == approvalID, route == request.endpointID else { throw RemoteError.wrongPeer }
                let ticket = try await registry.begin(
                    relay: endpoint, hostID: identity.hostID, hostName: Host.current().localizedName ?? channel.displayName,
                    hostPublicKey: identity.agreementKey.publicKey, now: now()
                )
                issuedTicket = ticket
                try requireConnectionGeneration(generation)
                guard workerApprovalID == approvalID else { throw CancellationError() }
                let scheme = channel == .production ? "myterm-companion" : "myterm-companion-dev"
                let serverKey = try Curve25519.Signing.PublicKey(rawRepresentation: link.serverRoute.publicKey)
                let approval = try RelayAdmissionApproval(request: request, relay: endpoint,
                    accountID: account.id, anchor: account.anchor, serverSigningKey: serverKey,
                    approver: link.approver, pairingURL: ticket.qrURL(scheme: scheme), now: now())
                workerPairing = (ticket, route)
                workerApproval = approval.code
                workerApprovalQRCode = try? Self.qrImage(for: approval.code)
                workerPairingExpiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(300)) }
                    catch { return }
                    guard let self, self.workerPairing?.ticket.ticketID == ticket.ticketID else { return }
                    self.cancelPairing()
                }
            } catch {
                if let issuedTicket { await registry.cancel(ticketID: issuedTicket.ticketID) }
                if let admittingEndpointID { await revokeIncompleteWorkerPairing(admittingEndpointID, link: link) }
                guard workerApprovalID == approvalID, connectionFence.accepts(generation) else { return }
                workerApprovalError = error.localizedDescription
            }
        }
    }

    private func revokeIncompleteWorkerPairing(_ endpointID: String, link: CompanionWorkerLink) async {
        do {
            try await makeWorkerClient(link.relay).revoke(account: link.account, key: link.approverRoute,
                                                        targetEndpointID: endpointID)
        } catch RemoteError.server(status: 400) {
            // The relay may never have received the original admission request.
        } catch {
            logger.error("Could not revoke an incomplete device approval: \(error.localizedDescription, privacy: .public)")
        }
    }

    func copyWorkerApproval() throws {
        guard let workerPairing, workerPairing.ticket.expiresAt > now(), let workerApproval else {
            throw RemoteError.expiredPairing
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(workerApproval, forType: .string) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func copyPairingLink() throws {
        guard isPairingModeActive, pendingPairing == nil,
              let ticket = activeTicket, ticket.expiresAt > now() else {
            throw RemoteError.expiredPairing
        }
        let value = try ticket.qrURL(scheme: channel == .production ? "myterm-companion" : "myterm-companion-dev").absoluteString
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(value, forType: .string) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    func answerPairing(approved: Bool) {
        guard let pendingPairing,
              let continuation = approvalContinuations.removeValue(forKey: pendingPairing.id) else {
            return
        }
        let acceptsApproval = approved
            && pairingApprovalGeneration.map(connectionFence.accepts) == true
        self.pendingPairing = nil
        pairingApprovalConnectionID = nil
        pairingApprovalGeneration = nil
        continuation.resume(returning: acceptsApproval)
    }

    func revoke(peer: PairedPeer) {
        Task { await revokePeer(peer) }
    }

    func takeControl(sessionID: TerminalSessionID) {
        locallyPausedSessions.remove(sessionID)
        clearLease(sessionID: sessionID)
        guard let route = routesBySession[sessionID],
              let session = appModel?.companionTerminalSession(sessionID) else { return }
        broadcastControlState(target: (
            route.workspaceID, route.groupID, route.tabID, sessionID, session
        ))
    }

    func workspaceDidChange() {
        if let appModel { for peer in peersByConnection.values { peer.browserSessions.prune(model: appModel) } }
        workspaceRevision &+= 1
        scheduleWorkspaceSnapshotBroadcast()
    }

    /// Collapses a burst of changes into one broadcast.
    ///
    /// A snapshot is the whole workspace state, so only the last one in a burst has any value —
    /// and an agent running in a pane reports activity continuously, each report ending here. Sent
    /// immediately, those rebuilt, re-encoded and re-sealed the full projection per peer on the
    /// main actor often enough to stop the websocket read loop draining, which cost the Mac its
    /// connection: the relay pings every 20s, allows 10s for the write, then closes.
    private func scheduleWorkspaceSnapshotBroadcast() {
        guard snapshotBroadcastTask == nil else { return }
        snapshotBroadcastTask = Task { [weak self] in
            try? await Task.sleep(for: Self.snapshotCoalescingWindow)
            guard let self else { return }
            self.snapshotBroadcastTask = nil
            guard !Task.isCancelled else { return }
            self.broadcastWorkspaceSnapshot()
        }
    }

    func sessionEnded(
        sessionID: TerminalSessionID,
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        message: String
    ) {
        guard endedSessions.insert(sessionID).inserted else { return }
        locallyPausedSessions.remove(sessionID)
        retiredControls.removeAll { $0.sessionID == sessionID }
        routesBySession.removeValue(forKey: sessionID)
        clearLease(sessionID: sessionID)
        for peer in peersByConnection.values {
            peer.attachedSessions.remove(sessionID)
            peer.attachingSessions.removeValue(forKey: sessionID)
            peer.attachingOverflow.remove(sessionID)
            guard peer.applicationChannel != nil else { continue }
            send(
                .error(
                    makeMetadata(
                        workspaceID: workspaceID,
                        groupID: groupID,
                        tabID: tabID,
                        sessionID: sessionID
                    ),
                    ErrorParameters(code: "session_ended", message: message, retryable: false)
                ),
                to: peer
            )
        }
        appModel?.companionTerminalSession(sessionID)?.setRemoteCaptureEnabled(false)
        workspaceDidChange()
    }

    func observe(
        session: any TerminalRemoteSession,
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        endedSessions.remove(sessionID)
        let route = SessionRoute(workspaceID: workspaceID, groupID: groupID, tabID: tabID)
        let previousRoute = routesBySession.updateValue(route, forKey: sessionID)
        session.setRemoteOutputHandler { [weak self] output in
            self?.publishOutput(
                output,
                workspaceID: workspaceID,
                groupID: groupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
        session.setRemoteGeometryHandler { [weak self, weak session] _ in
            guard let self, let session else { return }
            let target: TerminalTarget = (
                workspaceID, groupID, tabID, sessionID, session
            )
            self.broadcastControlState(target: target)
        }
        session.setRemoteTakeControlHandler { [weak self] in
            self?.takeControl(sessionID: sessionID)
        }
        if previousRoute != nil, previousRoute != route {
            let target: TerminalTarget = (
                workspaceID, groupID, tabID, sessionID, session
            )
            broadcastControlState(target: target)
            workspaceDidChange()
        }
    }

    func publishAgentActivity(
        _ report: AgentActivityReport,
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        for peer in peersByConnection.values where peer.applicationChannel != nil {
            let metadata = makeMetadata(
                workspaceID: workspaceID,
                groupID: groupID,
                tabID: tabID,
                sessionID: sessionID
            )
            send(
                .activity(metadata, ActivityParameters(state: report.activity.rawValue, occurredAt: .now)),
                to: peer
            )
        }
        if report.activity.needsAttention {
            publishPushNotification(
                report,
                workspaceID: workspaceID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
        workspaceDidChange()
    }

    private func runSignIn(relayAddress: String?, bootstrapURLText: String?,
                           discoverProtocol: Bool, registerWorkerAccount: Bool) async {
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
            let workerClient = makeWorkerClient(endpoint)
            let useWorker: Bool
            if discoverProtocol || registerWorkerAccount {
                useWorker = try await workerClient.supportsNativeRelay()
            } else {
                useWorker = usesWorkerRelay
            }
            if registerWorkerAccount && !useWorker { throw RemoteError.unsupportedVersion }
            #if !DEBUG && !MYTERM_RUST_WORKSPACES
            if useWorker { throw RemoteError.unsupportedVersion }
            #endif
            try Task.checkCancellation()
            let redirectScheme = channel.authenticationCallbackScheme
            stage = .callbackConfiguration
            let redirect = try validatedURL("\(redirectScheme)://companion-auth/callback")
            let attempt = try SignInAttempt(relay: endpoint, redirectURI: redirect)
            let deviceName = Host.current().localizedName ?? channel.displayName
            stage = .authorizationURL
            let authorizationURL: URL
            if let enrollment {
                authorizationURL = try attempt.registrationURL(
                    bootstrapToken: enrollment.token,
                    deviceName: deviceName,
                    deviceKind: "host"
                )
            } else if registerWorkerAccount {
                let login = try attempt.loginURL(deviceName: deviceName, deviceKind: "host")
                guard var registration = URLComponents(url: login, resolvingAgainstBaseURL: false) else {
                    throw RemoteError.invalidEndpoint
                }
                registration.path = "/auth/register"
                guard let url = registration.url else { throw RemoteError.invalidEndpoint }
                authorizationURL = url
            } else {
                authorizationURL = try attempt.loginURL(deviceName: deviceName, deviceKind: "host")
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
                let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false)
                let safeScheme = ["myterm", "myterm-dev", "myterm-companion", "https", "http"].contains(parts?.scheme ?? "") ? (parts?.scheme ?? "missing") : "other"
                let safeHost = ["auth", "companion-auth"].contains(parts?.host ?? "") ? (parts?.host ?? "missing") : "other"
                let safePath = parts?.path == "/callback" ? "/callback" : (parts?.path.isEmpty == true ? "empty" : "other")
                let isRelay = attempt.relay.hasSameOrigin(as: callback)
                let isLogin = parts?.path == "/auth/login"
                let isRegister = parts?.path == "/auth/register"
                let isInitialURL = callback == authorizationURL
                logger.error("Rejected callback destination scheme=\(safeScheme, privacy: .public) host=\(safeHost, privacy: .public) path=\(safePath, privacy: .public) relay=\(isRelay) login=\(isLogin) register=\(isRegister) initialURL=\(isInitialURL)")
                callbackFailure = failure
                throw RemoteError.invalidCallback
            }
            stage = .tokenExchange
            if useWorker {
                let session = try await workerClient.exchange(attempt: attempt, callback: callback)
                try Task.checkCancellation()
                stage = .connection
                try await linkWorkerRelay(client: workerClient, session: session)
                return
            }
            let client = makeHTTPClient(endpoint)
            let record = try await RelayAuthenticator(client: client, store: tokenStore).exchange(
                attempt: attempt,
                callback: callback
            )
            try Task.checkCancellation()
            stage = .persistence
            try configuration.saveAuthReference(CompanionAuthReference(
                relay: endpoint,
                accountID: record.accountID,
                deviceID: record.deviceID
            ))
            if keepsCurrentRelayDuringSignIn { disconnect() }
            configuration.relayText = endpoint.canonicalOrigin
            relayText = endpoint.canonicalOrigin
            hasLinkedRelay = true
            usesWorkerRelay = false
            requiresRelayEnrollment = false
            clearSignInNotice()
            configuration.connectionEnabled = true
            reconnectAttempt = 0
            isSigningIn = false
            stage = .connection
            await connectConfiguredRelay()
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

    private struct PreparedWorkerConnection {
        let link: CompanionWorkerLink
        let identity: CompanionHostIdentity
        let registry: PairingRegistry
        let pairedPeers: [PairedPeer]
        let transport: CloudflareCompanionTransport
        let events: AsyncThrowingStream<RelayTransportEvent, Error>
        let ready: RelayTransportEvent
    }

    private func linkWorkerRelay(client: CloudflareRelayClient, session: CloudflareRelayClient.Session) async throws {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let executable = LocalRustWorkspaceTerminalEngine.bundledExecutable else {
            throw AccountEnrollmentError.localAuthorityFailed
        }
        let endpoint = client.relay
        let link = try await workerLinkStore.prepare(relay: endpoint, accountID: session.accountId,
                                                     authorityExecutable: executable)
        try Task.checkCancellation()
        let account = try link.account
        let approver = try link.approverRoute
        do {
            // A successful signed action proves this local genesis previously committed.
            _ = try await client.connectTicket(account: account, key: approver)
        } catch RemoteError.authenticationRequired {
            try await client.establish(account: account, key: approver, signedIn: session)
        }
        try await workerLinkStore.recordEstablishedRelayLocation(link, executable: executable)
        if try await client.supportsCanonicalRouting() {
            try await workerLinkStore.publishRoutingRemovals(link, client: client, executable: executable)
        }
        try Task.checkCancellation()
        _ = try await client.admit(account: account, approvingKey: approver,
                                  endpointPublicKey: link.serverRoute.publicKey, kind: .server, relayEnabled: true)
        try Task.checkCancellation()
        let identity = try await identityStore.loadOrCreate()
        if status == .connected, workerLink?.relay == endpoint, workerLink?.accountID == session.accountId {
            clearSignInNotice()
            return
        }

        let prepared = try await prepareWorkerConnection(link: link, identity: identity)
        let reference = CompanionAuthReference(relay: endpoint, accountID: session.accountId,
                                               deviceID: identity.hostID, usesWorker: true)
        do {
            try Task.checkCancellation()
            try configuration.saveAuthReference(reference)
        } catch {
            await prepared.transport.disconnect()
            throw error
        }
        disconnect()
        configuration.relayText = endpoint.canonicalOrigin
        relayText = endpoint.canonicalOrigin
        configuration.connectionEnabled = true
        hasLinkedRelay = true
        usesWorkerRelay = true
        requiresRelayEnrollment = false
        signInRecovery = nil
        clearSignInNotice()
        installWorkerConnection(prepared, reference: reference, generation: connectionFence.begin())
        #else
        throw RemoteError.unsupportedVersion
        #endif
    }

    private func prepareWorkerConnection(link: CompanionWorkerLink, identity: CompanionHostIdentity) async throws
        -> PreparedWorkerConnection {
        let registry = PairingRegistry(persistence: PairedPeerStore(
            secrets: secrets, relay: link.relay, hostID: identity.hostID,
            accountID: link.accountID
        ))
        try await registry.restorePeers()
        let pairedPeers = await registry.pairedPeers()
        let transport = try CloudflareCompanionTransport(relay: link.relay, account: link.account,
                                                         key: link.serverRoute, hostID: identity.hostID, role: .host)
        do {
            let events = try await transport.connect(accessToken: "")
            let ready = try await withThrowingTaskGroup(of: RelayTransportEvent.self) { group in
                group.addTask {
                    guard let first = try await events.first(where: { _ in true }), case .ready = first else {
                        throw RemoteError.disconnected
                    }
                    return first
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    throw RemoteError.timedOut
                }
                defer { group.cancelAll() }
                guard let ready = try await group.next() else { throw RemoteError.disconnected }
                return ready
            }
            return PreparedWorkerConnection(link: link, identity: identity, registry: registry, pairedPeers: pairedPeers,
                                            transport: transport, events: events, ready: ready)
        } catch {
            await transport.disconnect()
            throw error
        }
    }

    private func installWorkerConnection(_ prepared: PreparedWorkerConnection,
                                         reference: CompanionAuthReference, generation: UUID) {
        workerLink = prepared.link
        identity = prepared.identity
        pairingRegistry = prepared.registry
        pairedPeers = prepared.pairedPeers
        notificationGrants = [:]
        transport = prepared.transport
        listen(to: prepared.events, endpoint: reference.relay, reference: reference,
               generation: generation, initialEvent: prepared.ready)
    }

    private func listen(to events: AsyncThrowingStream<RelayTransportEvent, Error>,
                        endpoint: RelayEndpoint, reference: CompanionAuthReference, generation: UUID,
                        initialEvent: RelayTransportEvent? = nil) {
        transportTask = Task { [weak self] in
            do {
                if let initialEvent {
                    await self?.handleTransportEvent(initialEvent, endpoint: endpoint,
                                                     reference: reference, generation: generation)
                }
                for try await event in events {
                    guard let self else { return }
                    await self.handleTransportEvent(event, endpoint: endpoint, reference: reference, generation: generation)
                }
                self?.transportEnded(error: nil, generation: generation)
            } catch {
                self?.transportEnded(error: error, generation: generation)
            }
        }
    }

    static func credentialAuthenticationUI(for channel: MyTermChannel) -> KeychainAuthenticationUI {
        channel == .development ? .fail : .allow
    }

    private func connectConfiguredRelay(allowSignIn: Bool = false) async {
        guard transportTask == nil, status != .connecting else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        let generation = connectionFence.begin()
        do {
            status = .connecting
            let endpoint = try configuredEndpoint()
            if let message = CompanionRelayChoice.unavailableMessage(for: endpoint, channel: channel,
                                                                     release: Bundle.main.releaseChannel) {
                status = .failed(message)
                return
            }
            let savedReference: CompanionAuthReference?
            do { savedReference = try configuration.loadAuthReference() }
            catch let error as RemoteError where error == .invalidResponse || error == .wrongPeer {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            guard let reference = savedReference,
                  reference.relay == endpoint else {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            if reference.usesWorker == true {
                guard let link = try await workerLinkStore.load(relay: endpoint, accountID: reference.accountID) else {
                    requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                    return
                }
                let identity = try await identityStore.loadOrCreate()
                guard identity.hostID == reference.deviceID else { throw RemoteError.wrongPeer }
                let prepared = try await prepareWorkerConnection(link: link, identity: identity)
                do { try requireConnectionGeneration(generation) }
                catch {
                    await prepared.transport.disconnect()
                    throw error
                }
                installWorkerConnection(prepared, reference: reference, generation: generation)
                return
            }
            if let preset = endpoint.hostedRelay, preset != .development,
               (try? await makeWorkerClient(endpoint).supportsNativeRelay()) == true {
                try requireConnectionGeneration(generation)
                requiresRelayEnrollment = true
                status = .signedOut
                return
            }
            let partition = TokenPartition(
                relay: endpoint,
                accountID: reference.accountID,
                deviceID: reference.deviceID
            )
            let storedRecord: TokenRecord?
            do { storedRecord = try await tokenStore.load(partition: partition) }
            catch let error as RemoteError where error == .invalidResponse || error == .wrongPeer {
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            guard let record = storedRecord else {
                try requireConnectionGeneration(generation)
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            try requireConnectionGeneration(generation)
            let identity = try await identityStore.loadOrCreate()
            let client = makeHTTPClient(endpoint)
            let manager = try RelayTokenManager(client: client, store: tokenStore, record: record)
            let token = try await manager.accessToken()
            try requireConnectionGeneration(generation)
            _ = try await client.registerHost(
                hostID: identity.hostID,
                name: Host.current().localizedName ?? channel.displayName,
                publicKey: identity.agreementKey.publicKey.x963Representation,
                bearer: token
            )
            let registry = PairingRegistry(
                persistence: PairedPeerStore(
                    secrets: secrets,
                    relay: endpoint,
                    hostID: identity.hostID
                )
            )
            try await registry.restorePeers()
            try requireConnectionGeneration(generation)
            pairedPeers = await registry.pairedPeers()
            notificationGrants = try await notificationGrantStore.load().filter {
                deviceID, _ in pairedPeers.contains(where: { $0.deviceID == deviceID })
            }
            await retryPushJournal()
            let transport = makeTransport(endpoint, identity.hostID, .host)
            let events = try await transport.connect(accessToken: token)
            try requireConnectionGeneration(generation)
            self.identity = identity
            httpClient = client
            tokenManager = manager
            pairingRegistry = registry
            self.transport = transport
            status = .connecting
            listen(to: events, endpoint: endpoint, reference: reference, generation: generation)
            reauthenticationTask?.cancel()
            reauthenticationTask = Task { [weak self] in
                await self?.keepAuthenticationCurrent(transport: transport,
                                                      manager: manager,
                                                      generation: generation)
            }
        } catch {
            guard connectionFence.accepts(generation) else { return }
            if error is KeychainError || error is KeychainInteractionPolicyError {
                logger.error("Companion credentials unavailable: \(error.localizedDescription, privacy: .public)")
                requireSignIn(.credentialsUnavailable, generation: generation, allowSignIn: allowSignIn)
                return
            }
            if Self.isAuthenticationFailure(error) {
                requireSignIn(.authorizationRejected, generation: generation, allowSignIn: allowSignIn)
                return
            }
            transportTask = nil
            status = .failed(error.localizedDescription)
            scheduleReconnect()
        }
    }

    private func handleTransportEvent(
        _ event: RelayTransportEvent,
        endpoint: RelayEndpoint,
        reference: CompanionAuthReference,
        generation: UUID
    ) async {
        guard connectionFence.accepts(generation) else { return }
        switch event {
        case .ready(let ready):
            reconnectAttempt = 0
            status = .connected
            clearSignInNotice()
            relayAcknowledgedExpiry = ready.expiresAt.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            Task { await CompanionConnectionLog.shared.record(category: "connection", "connected") }
        case .peer(let peer):
            if !peer.transportOnline {
                if usesWorkerRelay { removeWorkerPeer(peer.connectionID) }
                else { removeConnection(peer.connectionID) }
            }
        case .authenticated(let authenticated):
            relayAcknowledgedExpiry = Date(timeIntervalSince1970: TimeInterval(authenticated.expiresAt))
        case .authenticationUnavailable:
            // The relay kept the expiry it already had, so `relayAcknowledgedExpiry` is left where
            // it was and the refresh loop comes back to it well before it passes.
            Task { await CompanionConnectionLog.shared.record(
                category: "connection", "token refresh not accepted",
                detail: "retrying before expiry") }
        case .application(let connectionID, let payload):
            guard let incomingTransport = transport else { return }
            do {
                let queue: CompanionConnectionWorkQueue
                if let existing = workQueues[connectionID] {
                    queue = existing
                } else {
                    guard workQueues.count < 32 else { throw RemoteError.messageTooLarge }
                    queue = CompanionConnectionWorkQueue()
                    workQueues[connectionID] = queue
                }
                try queue.enqueue(cost: payload.count) { [weak self, weak queue] in
                    guard let self, self.connectionFence.accepts(generation) else { return }
                    defer {
                        if self.usesWorkerRelay, let queue, !queue.hasPendingOperations,
                           self.workQueues[connectionID] === queue {
                            self.workQueues.removeValue(forKey: connectionID)
                        }
                    }
                    do {
                        try await self.processApplicationPayload(
                            payload,
                            connectionID: connectionID,
                            endpoint: endpoint,
                            reference: reference,
                            generation: generation
                        )
                        try self.requireConnectionGeneration(generation)
                    } catch {
                        guard self.connectionFence.accepts(generation) else { return }
                        await self.disconnectConnection(connectionID)
                        if self.usesWorkerRelay {
                            do { try await incomingTransport.discardApplication(from: connectionID) }
                            catch { await incomingTransport.disconnect() }
                        }
                        return
                    }
                    do { try await incomingTransport.acknowledgeApplication(from: connectionID) }
                    catch { await incomingTransport.disconnect() }
                }
            } catch {
                await disconnectConnection(connectionID)
                if usesWorkerRelay { await incomingTransport.disconnect() }
            }
        }
    }

    private func processApplicationPayload(
        _ payload: Data,
        connectionID: UUID,
        endpoint: RelayEndpoint,
        reference: CompanionAuthReference,
        generation: UUID
    ) async throws {
        switch try RelayApplicationPacket.decode(payload) {
        case .pairingProposal(let sealed):
            try await handlePairingProposal(
                sealed,
                connectionID: connectionID,
                endpoint: endpoint,
                generation: generation
            )
        case .pairingResponse:
            throw RemoteError.invalidMessage
        case .encryptedFrame(let encrypted):
            try await handleEncryptedFrame(
                payload, encrypted: encrypted, connectionID: connectionID,
                endpoint: endpoint, reference: reference, generation: generation
            )
        }
    }

    private func handlePairingProposal(
        _ sealed: Data,
        connectionID: UUID,
        endpoint: RelayEndpoint,
        generation: UUID
    ) async throws {
        guard peersByConnection[connectionID] == nil,
              let identity, let registry = pairingRegistry else {
            throw RemoteError.invalidMessage
        }
        let proposal = try PairingCrypto.openProposal(
            sealed,
            relay: endpoint,
            hostID: identity.hostID,
            hostIdentity: identity.agreementKey
        )
        let approvedWorkerEndpoint: String?
        if usesWorkerRelay {
            guard let workerPairing, workerPairing.ticket.ticketID == proposal.ticketID,
                  try CloudflareCompanionTransport.connectionID(for: workerPairing.endpointID) == connectionID
            else { throw RemoteError.wrongPeer }
            approvedWorkerEndpoint = workerPairing.endpointID
        } else {
            approvedWorkerEndpoint = nil
        }
        if isPairingModeActive {
            pairingRotation.cancel()
        }
        let response: PairingResponse
        do {
            response = try await registry.authorize(
                proposal,
                hostPublicKey: identity.agreementKey.publicKey.x963Representation,
                hostNotificationSigningPublicKey: identity.notificationSigningKey.publicKey.x963Representation,
                workerEndpointID: approvedWorkerEndpoint
            ) { [weak self] proposal in
                if approvedWorkerEndpoint != nil { return true }
                guard let self else { return false }
                return await self.requestPairingApproval(
                    proposal,
                    connectionID: connectionID,
                    generation: generation
                )
            }
        } catch {
            await resumePairingModeAfterAttempt()
            throw error
        }
        guard connectionFence.accepts(generation),
              approvedWorkerEndpoint == nil || workerPairing?.ticket.ticketID == proposal.ticketID else {
            if response.approved {
                do { _ = try await registry.revoke(deviceID: proposal.clientDeviceID) }
                catch {
                    logger.error("Stale pairing rollback failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            throw CancellationError()
        }
        pairedPeers = await registry.pairedPeers()
        let clientKey = try P256.KeyAgreement.PublicKey(x963Representation: proposal.clientPublicKey)
        let sealedResponse = try PairingCrypto.sealResponse(
            response,
            relay: endpoint,
            hostID: identity.hostID,
            hostIdentity: identity.agreementKey,
            clientPublicKey: clientKey
        )
        guard let transport else { throw RemoteError.disconnected }
        let payload = try RelayApplicationPacket.pairingResponse(sealedResponse).encoded()
        if response.approved, let approvedWorkerEndpoint, let link = workerLink {
            // The peer is durably paired. Expiring the handoff must leave its route admitted.
            workerPairing = nil
            cancelPairing()
            do {
                try await transport.send(destinationConnectionID: connectionID, payload: payload)
            } catch {
                do { _ = try await registry.revoke(deviceID: proposal.clientDeviceID) }
                catch { logger.error("Incomplete pairing rollback failed: \(error.localizedDescription, privacy: .public)") }
                await revokeIncompleteWorkerPairing(approvedWorkerEndpoint, link: link)
                if connectionFence.accepts(generation) { pairedPeers = await registry.pairedPeers() }
                throw error
            }
            return
        }
        try await transport.send(destinationConnectionID: connectionID, payload: payload)
        if response.approved {
            cancelPairing()
        } else {
            await resumePairingModeAfterAttempt()
        }
    }

    private func requestPairingApproval(
        _ proposal: PairingProposal,
        connectionID: UUID,
        generation: UUID
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            guard pendingPairing == nil, connectionFence.accepts(generation) else {
                continuation.resume(returning: false)
                return
            }
            approvalContinuations[proposal.ticketID] = continuation
            pairingApprovalConnectionID = connectionID
            pairingApprovalGeneration = generation
            suspendPairingDisplayForApproval()
            pendingPairing = CompanionPairingPrompt(
                id: proposal.ticketID,
                deviceName: proposal.clientName
            )
        }
    }

    private func handleEncryptedFrame(
        _ packet: Data,
        encrypted: Data,
        connectionID: UUID,
        endpoint: RelayEndpoint,
        reference: CompanionAuthReference,
        generation: UUID
    ) async throws {
        guard let identity else { throw RemoteError.authenticationRequired }
        let existingPeer = peersByConnection[connectionID]
        let workerBinding = usesWorkerRelay ? try EncryptedEnvelope.decode(encrypted, relay: endpoint).binding : nil
        // Worker route IDs survive a client reconnect. A new hello establishes a new app epoch.
        let isNewHello = workerBinding?.purpose == .hello && workerBinding?.epoch != existingPeer?.helloEpoch
        if let peer = existingPeer, !isNewHello {
            if let application = peer.applicationChannel {
                let message = try await application.open(packet)
                try await handleApplicationMessage(message, from: peer)
            } else {
                let message = try await peer.helloChannel.open(packet)
                guard case .hello(let metadata, let acknowledgement) = message,
                      metadata.hostID == identity.hostID,
                      metadata.runtimeID == runtimeID,
                      acknowledgement.deviceID == peer.peer.deviceID else {
                    throw RemoteError.wrongPeer
                }
                let clientKey = try P256.KeyAgreement.PublicKey(
                    x963Representation: peer.peer.publicKey
                )
                let clientSigningKey = try P256.Signing.PublicKey(
                    x963Representation: peer.peer.notificationSigningPublicKey
                )
                try HelloHandshake.validate(
                    acknowledgement: acknowledgement,
                    to: peer.hostHello,
                    pinnedClientAgreementKey: clientKey,
                    pinnedClientNotificationSigningKey: clientSigningKey
                )
                guard let epoch = peer.hostHello.applicationEpoch else {
                    throw RemoteError.invalidMessage
                }
                peer.applicationChannel = SecureRelayChannel(
                    identity: identity.agreementKey,
                    pinnedPeer: clientKey,
                    outboundBinding: ChannelBinding(
                        relay: endpoint,
                        accountID: reference.accountID,
                        hostID: identity.hostID,
                        runtimeID: runtimeID,
                        epoch: epoch,
                        senderID: identity.hostID,
                        recipientID: peer.peer.deviceID,
                        purpose: .application,
                        direction: .hostToClient
                    ),
                    inboundBinding: ChannelBinding(
                        relay: endpoint,
                        accountID: reference.accountID,
                        hostID: identity.hostID,
                        runtimeID: runtimeID,
                        epoch: epoch,
                        senderID: peer.peer.deviceID,
                        recipientID: identity.hostID,
                        purpose: .application,
                        direction: .clientToHost
                    )
                )
                sendWorkspaceSnapshot(to: peer, requestID: nil)
            }
            return
        }

        let binding = try workerBinding ?? EncryptedEnvelope.decode(encrypted, relay: endpoint).binding
        try CompanionHostSecurity.validateInitialHelloBinding(
            binding,
            endpoint: endpoint,
            accountID: reference.accountID,
            hostID: identity.hostID
        )
        guard let registry = pairingRegistry,
              let paired = await registry.pairedPeers().first(where: {
                  $0.deviceID == binding.senderID
              }),
              existingPeer == nil || existingPeer?.peer.deviceID == paired.deviceID else { throw RemoteError.wrongPeer }
        if usesWorkerRelay {
            guard let endpointID = paired.workerEndpointID,
                  try CloudflareCompanionTransport.connectionID(for: endpointID) == connectionID else {
                throw RemoteError.wrongPeer
            }
        }
        let clientKey = try P256.KeyAgreement.PublicKey(x963Representation: paired.publicKey)
        let outboundBinding = ChannelBinding(
            relay: endpoint,
            accountID: reference.accountID,
            hostID: identity.hostID,
            runtimeID: nil,
            epoch: binding.epoch,
            senderID: identity.hostID,
            recipientID: paired.deviceID,
            purpose: .hello,
            direction: .hostToClient
        )
        let helloChannel = SecureRelayChannel(
            identity: identity.agreementKey,
            pinnedPeer: clientKey,
            outboundBinding: outboundBinding,
            inboundBinding: binding
        )
        let message = try await helloChannel.open(packet)
        guard case .hello(let metadata, let clientHello) = message,
              metadata.hostID == identity.hostID,
              metadata.runtimeID == nil,
              clientHello.deviceID == paired.deviceID,
              clientHello.agreementPublicKey == paired.publicKey else {
            throw RemoteError.wrongPeer
        }
        let hostHello = try HelloHandshake.response(
            to: clientHello,
            hostDeviceID: identity.hostID,
            agreementKey: identity.agreementKey.publicKey,
            notificationSigningKey: identity.notificationSigningKey.publicKey,
            capabilities: ["workspace-v1", "terminal-checkpoint-v1", "control-lease-v1", "browser-proxy-v1",
                           RemoteBrowserCookiePullRequest.capability, RemoteImageAbortPayload.capability,
                           ConversationTunnelParameters.capability]
        )
        try requireConnectionGeneration(generation)
        if let existingPeer, peersByConnection[connectionID] === existingPeer {
            let outboundQueue = existingPeer.outboundQueue
            removeConnection(connectionID, cancelWorkQueues: false)
            await outboundQueue.cancelAndWaitForCurrentOperation()
            try Task.checkCancellation()
            try requireConnectionGeneration(generation)
        }
        let peer = PeerConnection(
            connectionID: connectionID,
            peer: paired,
            helloChannel: helloChannel,
            helloEpoch: binding.epoch,
            clientHello: clientHello,
            hostHello: hostHello
        )
        peersByConnection[connectionID] = peer
        try await helloChannel.send(
            .hello(makeMetadata(), hostHello),
            destinationConnectionID: connectionID,
            over: requireTransport()
        )
    }

    private func handleApplicationMessage(
        _ message: InnerMessage,
        from peer: PeerConnection
    ) async throws {
        let messageMetadata = message.metadata
        // Captured before the dispatch, so the catch below can tell an attach that failed from an
        // input or resize that threw the same error type for an unrelated reason.
        let isAttach = message.kind == .attach
        guard let identity else { throw RemoteError.authenticationRequired }
        try CompanionHostSecurity.validateApplicationMetadata(
            messageMetadata,
            hostID: identity.hostID,
            runtimeID: runtimeID
        )
        do {
        switch message {
        case .browserTunnel(let metadata, let parameters):
            do { try await handleBrowserTunnel(metadata: metadata, parameters: parameters, peer: peer) }
            catch {
                // A missing artifact or retired tab affects one browser stream, not terminal control.
                if parameters.action == .open || parameters.action == .data {
                    send(.browserTunnel(metadata, .init(streamID: parameters.streamID, action: .close)), to: peer)
                }
            }
        case .conversationTunnel(_, let parameters):
            handleConversationTunnel(parameters, peer: peer)
        case .workspaceRequest(let metadata, _):
            sendWorkspaceSnapshot(to: peer, requestID: metadata.requestID)
        case .command(let metadata, let command):
            await handleCommand(metadata: metadata, command: command, peer: peer)
        case .attach(let metadata, let parameters):
            try await handleAttach(metadata: metadata, parameters: parameters, peer: peer)
        case .detach(let metadata, _):
            try handleDetach(metadata: metadata, peer: peer)
        case .controlRequest(let metadata, let request):
            try handleControl(metadata: metadata, request: request, peer: peer)
        case .input(let metadata, let input):
            try handleInput(metadata: metadata, input: input, peer: peer)
        case .resize(let metadata, let resize):
            try handleResize(metadata: metadata, resize: resize, peer: peer)
        default:
            throw RemoteError.invalidMessage
        }
        } catch ControlPacketError.retiredLease {
            let target = try terminalTarget(messageMetadata, allowingAttachedPeer: peer)
            send(.error(messageMetadata, ErrorParameters(code: "control_denied",
                 message: "You no longer control this terminal. Request control to type or resize.",
                 retryable: false)), to: peer)
            broadcastControlState(target: target)
        } catch TerminalRemoteSessionError.inputTemporarilyUnavailable
            where message.kind == .input || message.kind == .resize {
            send(.error(messageMetadata, ErrorParameters(code: "terminal_input_unavailable",
                message: TerminalRemoteSessionError.inputTemporarilyUnavailable.localizedDescription,
                retryable: false)), to: peer)
        } catch let error as TerminalRemoteSessionError where isAttach {
            // One session's attach going wrong is that session's problem. Letting it out of here
            // reaches the catch that drops the whole transport, so a single busy terminal took the
            // device's connection down with it and the reconnect loop started again on the same
            // session. Tell the peer to re-attach that one session instead.
            //
            // Only for an attach. `handleInput` and `handleResize` throw this type too, for a stale
            // generation, and converting those would tell the companion to re-attach and spend its
            // retry budget when no attach had failed.
            if let sessionID = messageMetadata.sessionID {
                let session = TerminalSessionID(rawValue: sessionID)
                peer.attachingSessions.removeValue(forKey: session)
                peer.attachingOverflow.remove(session)
                // This peer is now neither attaching nor attached, so capture has to be recomputed.
                // Leaving it on kept the session filling a replay buffer for a viewer that had gone,
                // and the key this clears is how disconnect cleanup would have found it later.
                updateRemoteCapture(sessionID: session)
            }
            logger.error(
                "Attach failed for one session: \(error.localizedDescription, privacy: .public)")
            send(.error(messageMetadata, ErrorParameters(code: Self.attachRetryableCode,
                 message: "The terminal isn’t ready. Check it on the Mac, then retry.",
                 retryable: true)), to: peer)
        }
    }

    /// Told to the companion when an attach failed in a way a fresh attach can fix. Distinct from
    /// `control_denied`, which is about the lease rather than the buffer.
    static let attachRetryableCode = "attach_retry"

    private func browserTarget(_ metadata: MessageMetadata, peer: PeerConnection) throws -> (CompanionBrowserRoute, URL) {
        guard peersByConnection[peer.connectionID] === peer, peer.applicationChannel != nil,
              let appModel else { throw RemoteError.wrongPeer }
        let route = try CompanionBrowserRoute(metadata)
        return (route, try appModel.companionBrowserURL(route: route))
    }

    private func handleBrowserTunnel(metadata: MessageMetadata, parameters: BrowserTunnelParameters,
                                     peer: PeerConnection) async throws {
        let (route, url) = try browserTarget(metadata, peer: peer)
        let scriptPermission = try appModel?.store.resolvedSettings(for: WorkspaceID(rawValue: route.workspaceID)).allowsLocalFileJavaScript ?? false
        if let existing = peer.browserSessions.native[route], existing.sourceURL != url || existing.allowsLocalFileJavaScript != scriptPermission {
            peer.browserSessions.closeNative(route: route)
        }
        if peer.browserSessions.native[route] == nil {
            guard parameters.action == .open else {
                if parameters.action == .data { send(.browserTunnel(metadata, .init(streamID: parameters.streamID, action: .close)), to: peer) }
                return
            }
            let idleCandidates = peersByConnection.values.flatMap { connection in
                connection.browserSessions.native.map { (connection, $0.key, $0.value.tunnel) }
            }
            for (connection, candidateRoute, candidateTunnel) in idleCandidates {
                if !(await candidateTunnel.hasOpenStreams()),
                   connection.browserSessions.native[candidateRoute]?.openingStreams.isEmpty == true,
                   connection.browserSessions.native[candidateRoute]?.tunnel === candidateTunnel {
                    connection.browserSessions.closeNative(route: candidateRoute)
                }
            }
            guard try browserTarget(metadata, peer: peer).1 == url else { throw CompanionCommandError.wrongTarget }
            guard peer.browserSessions.native.count < 4,
                  peersByConnection.values.reduce(0, { $0 + $1.browserSessions.native.count }) < 8 else {
                send(.browserTunnel(metadata, .init(streamID: parameters.streamID, action: .close)), to: peer)
                return
            }
            let artifact = url.isFileURL ? CompanionBrowserArtifactServer(artifact: try CompanionBrowserArtifact(selectedFile: url, allowsJavaScript: scriptPermission)) : nil
            // Pure parsing of the pane's own URL: nothing here awaits, so the peer's message queue never blocks.
            let anchor = url.isFileURL ? NativeBrowserDestinationPolicy.LocalAnchor.none : NativeBrowserDestinationPolicy().anchor(for: url)
            // Tabs sharing a profile share one cookie jar, so they must share a virtual name per host.
            let scopeID = (try? appModel?.companionBrowserProfile(route: route))?.persistentStoreID ?? route.tabID
            let loopback = CompanionLoopbackForwarder.make(
                anchor: anchor, scopeID: scopeID, routeLabel: "\(route.workspaceID.uuidString)/\(route.tabID.uuidString)")
            let tunnel = RemoteBrowserHostTunnel(send: { [weak self, weak peer] parameters in
                guard let self, let peer else { throw RemoteError.disconnected }
                try await self.sendBrowserTunnel(parameters, metadata: metadata, peer: peer)
            }, resolve: { host, port in
                if host.lowercased() == CompanionBrowserArtifact.hostname || host.lowercased().hasSuffix("." + CompanionBrowserArtifact.hostname) {
                    guard port == 80, let artifact else { throw CompanionCommandError.wrongTarget }
                    try await artifact.registerVirtualOrigin(host)
                    return try await artifact.endpoint()
                }
                if CompanionLoopbackForwarder.isVirtualHost(host) {
                    // Only a local-anchored tunnel has a forwarder, and it accepts only its own suffix.
                    guard let loopback else { throw CompanionCommandError.wrongTarget }
                    try await loopback.registerVirtualHost(host)
                    return try await loopback.endpoint(port: port)
                }
                return try await NativeBrowserDestinationPolicy().resolve(host: host, port: port)
            })
            peer.browserSessions.native[route] = .init(tunnel: tunnel, artifact: artifact, loopback: loopback, sourceURL: url, allowsLocalFileJavaScript: scriptPermission)
        }
        guard let entry = peer.browserSessions.native[route] else { throw RemoteError.invalidMessage }
        // Socket establishment cannot hold the peer's terminal/control application queue.
        if parameters.action == .open {
            peer.browserSessions.native[route]?.openingStreams.insert(parameters.streamID)
            Task { [weak self, weak peer] in
                defer {
                    if let peer, peer.browserSessions.native[route]?.tunnel === entry.tunnel {
                        peer.browserSessions.native[route]?.openingStreams.remove(parameters.streamID)
                    }
                }
                do { try await entry.tunnel.receive(parameters) }
                catch {
                    guard let self, let peer else { return }
                    self.logger.error("Remote browser tunnel failed: \(error.localizedDescription, privacy: .public)")
                    if (try? self.browserTarget(metadata, peer: peer)) != nil {
                        self.send(.browserTunnel(metadata, .init(streamID: parameters.streamID, action: .close)), to: peer)
                    }
                }
            }
        } else { try await entry.tunnel.receive(parameters) }
    }

    /// Resolves the profile a cookie command may touch. The companion names the store it expects and
    /// the host only serves it when that matches the route's own profile, so a peer cannot read or
    /// seed a jar belonging to a workspace it was not handed.
    private func browserCookieProfile(
        _ metadata: MessageMetadata,
        peer: PeerConnection,
        expecting profileStoreID: UUID
    ) throws -> BrowserDataProfile {
        let (route, _) = try browserTarget(metadata, peer: peer)
        guard let appModel else { throw RemoteError.offline }
        let profile = try appModel.companionBrowserProfile(route: route)
        guard profile.persistentStoreID == profileStoreID else {
            throw CompanionCommandError.wrongTarget
        }
        // Checked against the profile rather than the route's workspace: the jar is shared, so every
        // workspace on it has to have agreed.
        guard appModel.companionSharesBrowserSignIns(profile: profile) else {
            throw CompanionCommandError.browserCookieSharingDisabled
        }
        return profile
    }

    private func handleBrowserCookiePull(metadata: MessageMetadata, command: CommandParameters,
                                         peer: PeerConnection) async throws -> Data {
        let request: RemoteBrowserCookiePullRequest
        do { request = try JSONDecoder().decode(RemoteBrowserCookiePullRequest.self, from: command.payload) }
        catch { throw CompanionCommandError.invalidPayload }
        let profile = try browserCookieProfile(metadata, peer: peer, expecting: request.profileStoreID)
        let response = await BrowserCookieStore(persistentStoreID: profile.persistentStoreID)
            .page(after: request.cursor)
        logger.trace("Served \(response.cookies.count, privacy: .public) browser cookies to a companion")
        return try JSONEncoder().encode(response)
    }

    private func handleBrowserCookiePush(metadata: MessageMetadata, command: CommandParameters,
                                         peer: PeerConnection) async throws -> Data {
        let request: RemoteBrowserCookiePushRequest
        do { request = try JSONDecoder().decode(RemoteBrowserCookiePushRequest.self, from: command.payload) }
        catch { throw CompanionCommandError.invalidPayload }
        let profile = try browserCookieProfile(metadata, peer: peer, expecting: request.profileStoreID)
        let store = BrowserCookieStore(persistentStoreID: profile.persistentStoreID)
        let accepted = await store.apply(request.cookies)
        let removed = await store.remove(request.removed)
        logger.trace(
            "Stored \(accepted, privacy: .public) and deleted \(removed, privacy: .public) browser cookies from a companion, chunk \(request.chunkIndex + 1, privacy: .public) of \(request.chunkCount, privacy: .public)"
        )
        return try JSONEncoder().encode(
            RemoteBrowserCookiePushResponse(acceptedCount: accepted, removedCount: removed))
    }

    private func sendBrowserTunnel(_ parameters: BrowserTunnelParameters, metadata: MessageMetadata,
                                   peer: PeerConnection) throws {
        guard (try? browserTarget(metadata, peer: peer)) != nil else { return }
        send(.browserTunnel(metadata, parameters), to: peer)
    }

    private func handleCommand(
        metadata: MessageMetadata,
        command: CommandParameters,
        peer: PeerConnection
    ) async {
        do {
            if try sendCloseConfirmationIfRequired(
                metadata: metadata,
                command: command,
                peer: peer
            ) {
                return
            }
            let result: Data?
            switch command.operation {
            case .conversationAttach:
                // Replies when it is done.
                try startConversationAttach(metadata: metadata, command: command, peer: peer)
                return
            case .terminalAbortImage:
                let payload = try JSONDecoder().decode(RemoteImageAbortPayload.self, from: command.payload)
                let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
                imageAssembler.cancel(connectionID: peer.connectionID, sessionID: target.sessionID,
                                      transferID: payload.transferID)
                result = nil
            case .terminalPasteImageChunk:
                let payload = try JSONDecoder().decode(
                    RemoteImageChunkPayload.self,
                    from: command.payload
                )
                let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
                guard peer.attachedSessions.contains(target.sessionID) else {
                    throw CompanionCommandError.wrongTarget
                }
                guard target.session.remoteGeneration == payload.generation else {
                    throw TerminalRemoteSessionError.staleGeneration
                }
                try requireAuthorizedLease(
                    payload.leaseID,
                    connectionID: peer.connectionID,
                    target: target
                )
                if let image = try imageAssembler.ingest(
                    payload,
                    connectionID: peer.connectionID,
                    sessionID: target.sessionID
                ) {
                    try target.session.pasteRemoteImage(image)
                }
                result = nil
            case .terminalPasteImage:
                let payload = try JSONDecoder().decode(
                    RemoteTerminalImagePayload.self,
                    from: command.payload
                )
                let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
                guard peer.attachedSessions.contains(target.sessionID) else {
                    throw CompanionCommandError.wrongTarget
                }
                try requireAuthorizedLease(
                    payload.leaseID,
                    connectionID: peer.connectionID,
                    target: target
                )
                try target.session.pasteRemoteImage(payload)
                result = nil
            case .browserInteract:
                throw CompanionCommandError.unsupportedOperation
            case .browserCookiePull:
                result = try await handleBrowserCookiePull(metadata: metadata, command: command, peer: peer)
            case .browserCookiePush:
                result = try await handleBrowserCookiePush(metadata: metadata, command: command, peer: peer)
            case .notificationRegister:
                guard !usesWorkerRelay else { throw RemoteError.unsupportedVersion }
                guard command.payload.count <= 256 * 1_024 else { throw RemoteError.messageTooLarge }
                let grant = try JSONDecoder().decode(
                    NotificationGrantRegistration.self,
                    from: command.payload
                )
                try await notificationGrantStore.save(grant, deviceID: peer.peer.deviceID)
                notificationGrants[peer.peer.deviceID] = grant
                result = nil
            case .notificationRevoke:
                guard !usesWorkerRelay else { throw RemoteError.unsupportedVersion }
                _ = try JSONDecoder().decode(RemoteEmptyPayload.self, from: command.payload)
                try await notificationGrantStore.remove(deviceID: peer.peer.deviceID)
                notificationGrants.removeValue(forKey: peer.peer.deviceID)
                result = nil
            case .diagnosticsUpload:
                guard let diagnosticsStore else { throw RemoteError.offline }
                guard command.payload.count <= 192 * 1_024 else {
                    throw RemoteError.messageTooLarge
                }
                let upload = try JSONDecoder().decode(RemoteDiagnosticsPayload.self,
                                                      from: command.payload)
                // An upload the store turns down, for arriving too soon or being unreadable, is
                // the peer's problem to retry, not a reason to drop the connection. The two are
                // reported apart: flattening them both into `invalidMessage` told the user their
                // logs were corrupt when all they had done was tap Send twice inside the window.
                do { try await diagnosticsStore.accept(upload, deviceID: peer.peer.deviceID) }
                catch CompanionDiagnosticsError.tooFrequent {
                    throw CompanionCommandError.diagnosticsTooFrequent
                }
                catch { throw RemoteError.invalidMessage }
                result = nil
            default:
                guard let appModel else { throw RemoteError.offline }
                result = try await appModel.performCompanionCommandAwaitingTerminalStop(
                    metadata: metadata, command: command,
                    peerSupportsConversations: peer.supportsConversations,
                    peerSeesConversations: peer.sawConversationTabs)
                workspaceRevision &+= 1
                for connection in peersByConnection.values { connection.browserSessions.prune(model: appModel) }
            }
            send(
                .commandResult(
                    makeMetadata(requestID: metadata.requestID),
                    CommandResultParameters(succeeded: true, result: result)
                ),
                to: peer
            )
            // An upload changes no workspace, so telling every peer one changed is pure cost.
            if command.operation != .notificationRegister,
               command.operation != .notificationRevoke,
               command.operation != .terminalPasteImage,
               command.operation != .terminalPasteImageChunk,
               command.operation != .terminalAbortImage,
               command.operation != .diagnosticsUpload,
               command.operation != .browserCookiePull,
               command.operation != .browserCookiePush {
                broadcastWorkspaceSnapshot()
            }
        } catch {
            let controlFailure = error is ControlPacketError || (error as? RemoteError) == .controlDenied
            let code = controlFailure ? "control_denied" : (error as? CompanionCommandError)?.code ?? "command_failed"
            send(
                .commandResult(
                    makeMetadata(requestID: metadata.requestID),
                    CommandResultParameters(
                        succeeded: false,
                        errorCode: code,
                        errorMessage: controlFailure ? "You no longer control this terminal. Request control before pasting." : error.localizedDescription
                    )
                ),
                to: peer
            )
            if controlFailure, let target = try? terminalTarget(metadata, allowingAttachedPeer: peer) {
                broadcastControlState(target: target)
            }
        }
    }

    private func sendCloseConfirmationIfRequired(
        metadata: MessageMetadata,
        command: CommandParameters,
        peer: PeerConnection
    ) throws -> Bool {
        guard command.operation == .workspaceClose || command.operation == .tabClose else {
            return false
        }
        guard let appModel else { throw RemoteError.offline }
        let payload: RemoteClosePayload
        do { payload = try JSONDecoder().decode(RemoteClosePayload.self, from: command.payload) }
        catch { throw CompanionCommandError.invalidPayload }

        let processNames: [String]
        let boundSessionID: UUID?
        if command.operation == .workspaceClose {
            guard let rawWorkspaceID = metadata.workspaceID else {
                throw CompanionCommandError.wrongTarget
            }
            processNames = try appModel.companionWorkspaceProcessNames(
                WorkspaceID(rawValue: rawWorkspaceID)
            )
            boundSessionID = nil
        } else {
            guard let rawWorkspaceID = metadata.workspaceID,
                  let rawGroupID = metadata.groupID,
                  let rawTabID = metadata.tabID else {
                throw CompanionCommandError.wrongTarget
            }
            let info = try appModel.companionTabProcessInfo(
                workspaceID: WorkspaceID(rawValue: rawWorkspaceID),
                groupID: TabGroupID(rawValue: rawGroupID),
                tabID: TabID(rawValue: rawTabID)
            )
            processNames = info.processNames
            boundSessionID = info.sessionID?.rawValue
            if let suppliedSessionID = metadata.sessionID,
               suppliedSessionID != boundSessionID {
                throw CompanionCommandError.wrongTarget
            }
        }
        guard !processNames.isEmpty else { return false }

        let binding = CompanionCloseBinding(
            connectionID: peer.connectionID,
            runtimeID: runtimeID,
            operation: command.operation,
            workspaceID: metadata.workspaceID,
            groupID: metadata.groupID,
            tabID: metadata.tabID,
            sessionID: boundSessionID
        )
        if payload.confirmedActiveProcesses,
           let token = payload.confirmationToken,
           closeConfirmations.consume(
               token: token,
               binding: binding,
               currentProcessNames: processNames,
               now: now()
           ) {
            return false
        }

        let confirmation = closeConfirmations.issue(
            binding: binding,
            processNames: processNames,
            now: now()
        )
        let result = try JSONEncoder().encode(confirmation)
        send(
            .commandResult(
                makeMetadata(requestID: metadata.requestID),
                CommandResultParameters(
                    succeeded: false,
                    result: result,
                    errorCode: "confirmation_required",
                    errorMessage: "Confirm closing the active processes on the phone."
                )
            ),
            to: peer
        )
        return true
    }

    private func handleAttach(
        metadata: MessageMetadata,
        parameters: AttachParameters,
        peer: PeerConnection
    ) async throws {
        let target = try terminalTarget(metadata)
        // A detached terminal host starts asynchronously. Waiting here keeps a companion from
        // spending its attach retry budget before the original process is ready for a checkpoint.
        let startupDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while target.session.isStarting {
            try Task.checkCancellation()
            guard peersByConnection[peer.connectionID] === peer,
                  peer.applicationChannel != nil else { throw CancellationError() }
            guard try terminalTarget(metadata).session === target.session else {
                throw TerminalRemoteSessionError.staleGeneration
            }
            guard ContinuousClock.now < startupDeadline else {
                throw TerminalRemoteSessionError.notRunning
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // The await also lets a tab close, move, restart, or a peer disconnect. Re-resolve both
        // identities before enabling capture or using the old target's terminal checkpoint.
        try Task.checkCancellation()
        guard peersByConnection[peer.connectionID] === peer,
              peer.applicationChannel != nil else { throw CancellationError() }
        guard try terminalTarget(metadata).session === target.session else {
            throw TerminalRemoteSessionError.staleGeneration
        }
        target.session.setRemoteCaptureEnabled(true)
        // A resume is only honoured for the run the sequence was counted in. `remoteReplay` checks
        // the sequence alone, and a restarted terminal begins again at zero, so an old sequence
        // can sit inside the new run's range: replaying there would hand the companion another
        // process's output as a continuation of what it last saw. No generation, or a different
        // one, means a checkpoint instead.
        if !parameters.requireCheckpoint, let after = parameters.afterSequence,
           let generation = parameters.generation,
           generation == target.session.remoteGeneration {
            peer.attachingSessions[target.sessionID] = []
            let replay = try target.session.remoteReplay(after: after)
            for output in replay {
                try await sendOutputAwaiting(output, target: target, to: peer)
            }
            if try await finishAttaching(target: target, peer: peer) == .attached { return }
            // The replay could not catch up with what the session is still producing, so fall
            // through and send a snapshot instead of replaying forever.
        }

        for attempt in 0...Self.maximumAttachCheckpointRetakes {
            try await sendCheckpoint(target: target, peer: peer, metadata: metadata)
            guard attempt < Self.maximumAttachCheckpointRetakes else {
                // Out of attempts against a session that keeps outrunning its own snapshot, so stop
                // chasing it and claim it. Refusing instead is what left a busy terminal unattached
                // until its output stopped.
                flushAndClaim(target: target, peer: peer)
                return
            }
            if try await finishAttaching(target: target, peer: peer) == .attached { return }
        }
    }

    /// How many times a snapshot may be *retaken* when output keeps outrunning it, on top of the
    /// first one. Each retake copies the scrollback on the main actor, so this stays small.
    private static let maximumAttachCheckpointRetakes = 1

    /// How many flush rounds an attach gets before it gives up on replaying the delta. Bounded
    /// because a session emitting output as fast as the link carries it refills the buffer on every
    /// round, and an unbounded loop never reaches `attachedSessions`.
    private static let maximumAttachDrainRounds = 4

    private func sendCheckpoint(
        target: TerminalTarget,
        peer: PeerConnection,
        metadata: MessageMetadata
    ) async throws {
        let checkpoint = try target.session.remoteCheckpoint()
        // No await between the snapshot and the buffer reset, so nothing produced in between is
        // counted twice or lost.
        peer.attachingSessions[target.sessionID] = []
        let transferID = UUID()
        let chunkSize = usesWorkerRelay ? 32 * 1_024 : 512 * 1_024
        let count = max(1, Int(ceil(Double(checkpoint.bytes.count) / Double(chunkSize))))
        // The size is the number worth having: a checkpoint large enough to occupy the main actor
        // is what stops this process answering the relay's heartbeat, and nothing recorded it.
        Task { await CompanionConnectionLog.shared.record(
            category: "terminal", "sending checkpoint",
            detail: "session=\(CompanionConnectionLog.short(target.sessionID)) bytes=\(checkpoint.bytes.count) chunks=\(count)") }
        for index in 0..<count {
            let start = index * chunkSize
            let end = min(start + chunkSize, checkpoint.bytes.count)
            let bytes = checkpoint.bytes.subdata(in: start..<end)
            try await requireApplicationChannel(peer).send(
                .checkpointChunk(
                    makeMetadata(
                        requestID: metadata.requestID,
                        workspaceID: target.workspaceID,
                        groupID: target.groupID,
                        tabID: target.tabID,
                        sessionID: target.sessionID
                    ),
                    CheckpointChunkParameters(
                        transferID: transferID,
                        generation: checkpoint.generation,
                        sequence: checkpoint.sequence,
                        chunkIndex: index,
                        chunkCount: count,
                        totalBytes: checkpoint.bytes.count,
                        bytes: bytes
                    )
                ),
                destinationConnectionID: peer.connectionID,
                over: requireTransport()
            )
        }
    }

    private func handleDetach(metadata: MessageMetadata, peer: PeerConnection) throws {
        let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
        peer.attachedSessions.remove(target.sessionID)
        peer.attachingSessions.removeValue(forKey: target.sessionID)
        peer.attachingOverflow.remove(target.sessionID)
        imageAssembler.cancel(
            connectionID: peer.connectionID,
            sessionID: target.sessionID
        )
        let releasedLease = leases[target.sessionID]?.lease?.connectionID == peer.connectionID
        if releasedLease {
            clearLease(sessionID: target.sessionID)
        }
        updateRemoteCapture(sessionID: target.sessionID)
        if releasedLease { broadcastControlState(target: target) }
    }

    enum AttachOutcome: Equatable {
        case attached
        /// The delta could not be flushed within the bound, or was dropped on overflow. A fresh
        /// snapshot supersedes whatever was buffered, so the caller takes one instead of failing.
        case needsFreshCheckpoint
    }

    /// Flushes the output buffered while a session was attaching, then claims the session.
    ///
    /// Bounded on purpose. The buffer refills while each send is awaited, so a session producing
    /// output as fast as the link carries it kept this loop running and never reached
    /// `attachedSessions` — which left the companion with no output and no control, showing
    /// "Restoring terminal…" until the session happened to go quiet.
    private func finishAttaching(
        target: TerminalTarget,
        peer: PeerConnection
    ) async throws -> AttachOutcome {
        for _ in 0..<Self.maximumAttachDrainRounds {
            if peer.attachingOverflow.contains(target.sessionID) {
                peer.attachingSessions[target.sessionID] = []
                peer.attachingOverflow.remove(target.sessionID)
                return .needsFreshCheckpoint
            }
            guard let pending = peer.attachingSessions[target.sessionID], !pending.isEmpty else {
                claimAttached(target: target, peer: peer)
                return .attached
            }
            peer.attachingSessions[target.sessionID] = []
            for output in pending.sorted(by: { $0.sequence < $1.sequence }) {
                try await sendOutputAwaiting(output, target: target, to: peer)
            }
        }
        return .needsFreshCheckpoint
    }

    /// Hands over whatever is still buffered and claims the session, in one step with no `await` in
    /// between. That matters: the queueing is what makes it safe to stop draining.
    ///
    /// The buffered delta cannot simply be dropped. The companion only accepts output at
    /// `sequence + 1`, and a gap makes it invalidate its buffer and ask for another checkpoint — on a
    /// session busy enough to get here, that resync arrives straight back in this function. So the
    /// remainder is queued rather than awaited: it is bounded by the 4 MiB attach buffer, it keeps
    /// the sequence unbroken, and ordering holds because live output uses this same queue.
    private func flushAndClaim(target: TerminalTarget, peer: PeerConnection) {
        let pending = peer.attachingSessions[target.sessionID] ?? []
        for output in pending.sorted(by: { $0.sequence < $1.sequence }) {
            sendOutput(output, target: target, to: peer)
        }
        claimAttached(target: target, peer: peer)
    }

    /// Claims the session for this peer. Synchronous, and called with the pending buffer already
    /// handed over, so live output cannot overtake it: `sendOutput` only starts addressing this peer
    /// once `attachedSessions` contains the session.
    private func claimAttached(target: TerminalTarget, peer: PeerConnection) {
        peer.attachingSessions.removeValue(forKey: target.sessionID)
        peer.attachingOverflow.remove(target.sessionID)
        peer.attachedSessions.insert(target.sessionID)
        broadcastControlState(target: target)
    }

    private func handleControl(
        metadata: MessageMetadata,
        request: ControlRequestParameters,
        peer: PeerConnection
    ) throws {
        let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
        guard peer.attachedSessions.contains(target.sessionID) else {
            throw CompanionCommandError.wrongTarget
        }
        var state = leases[target.sessionID] ?? ControllerLeaseState()
        do {
            // A request made from a stale view of control must not displace a controller the
            // client never saw.
            if let observed = request.observed, request.action == .acquire || request.action == .takeover,
               !observed.matches(currentLeaseID: state.lease?.leaseID) {
                throw RemoteError.controlDenied
            }
            switch request.action {
            case .acquire:
                let lease = try state.acquire(connectionID: peer.connectionID)
                if leases[target.sessionID]?.lease?.leaseID != lease.leaseID {
                    retireControl(sessionID: target.sessionID)
                }
                leases[target.sessionID] = state
                locallyPausedSessions.insert(target.sessionID)
                target.session.setRemoteControllerName(peer.peer.name)
                target.session.setRemoteControllerActive(true)
                scheduleLeaseExpiry(lease, target: target)
            case .renew:
                guard let leaseID = request.leaseID else { throw RemoteError.controlDenied }
                let lease = try state.renew(leaseID: leaseID, connectionID: peer.connectionID)
                leases[target.sessionID] = state
                scheduleLeaseExpiry(lease, target: target)
            case .release:
                guard let leaseID = request.leaseID else { throw RemoteError.controlDenied }
                try state.release(leaseID: leaseID, connectionID: peer.connectionID)
                retireControl(sessionID: target.sessionID)
                leases[target.sessionID] = state
                clearLease(sessionID: target.sessionID)
            case .takeover:
                retireControl(sessionID: target.sessionID)
                let lease = state.takeover(connectionID: peer.connectionID)
                leases[target.sessionID] = state
                locallyPausedSessions.insert(target.sessionID)
                target.session.setRemoteControllerName(peer.peer.name)
                target.session.setRemoteControllerActive(true)
                scheduleLeaseExpiry(lease, target: target)
            }
        } catch RemoteError.controlDenied {
            if state.lease == nil { retireControl(sessionID: target.sessionID) }
            leases[target.sessionID] = state
            if state.lease == nil {
                clearLease(sessionID: target.sessionID)
            }
            send(
                .error(
                    makeMetadata(
                        requestID: metadata.requestID,
                        workspaceID: target.workspaceID,
                        groupID: target.groupID,
                        tabID: target.tabID,
                        sessionID: target.sessionID
                    ),
                    ErrorParameters(
                        code: "control_denied",
                        message: RemoteError.controlDenied.localizedDescription,
                        retryable: true
                    )
                ),
                to: peer
            )
        }
        broadcastControlState(target: target)
    }

    private func handleInput(
        metadata: MessageMetadata,
        input: InputParameters,
        peer: PeerConnection
    ) throws {
        let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
        guard peer.attachedSessions.contains(target.sessionID) else {
            throw CompanionCommandError.wrongTarget
        }
        try requireAuthorizedLease(
            input.leaseID,
            connectionID: peer.connectionID,
            target: target
        )
        try target.session.sendRemoteInput(input.bytes, generation: input.generation)
    }

    private func handleResize(
        metadata: MessageMetadata,
        resize: ResizeParameters,
        peer: PeerConnection
    ) throws {
        let target = try terminalTarget(metadata, allowingAttachedPeer: peer)
        guard peer.attachedSessions.contains(target.sessionID) else {
            throw CompanionCommandError.wrongTarget
        }
        try requireAuthorizedLease(
            resize.leaseID,
            connectionID: peer.connectionID,
            target: target
        )
        try target.session.resizeRemotely(
            columns: resize.columns,
            rows: resize.rows,
            generation: resize.generation
        )
    }

    private func requireAuthorizedLease(
        _ leaseID: UUID,
        connectionID: UUID,
        target: TerminalTarget
    ) throws {
        var state = leases[target.sessionID] ?? ControllerLeaseState()
        let authorized = state.authorizes(
            leaseID: leaseID,
            connectionID: connectionID,
            now: now()
        )
        if !authorized, state.lease == nil { retireControl(sessionID: target.sessionID) }
        leases[target.sessionID] = state
        guard authorized else {
            if state.lease == nil {
                clearLease(sessionID: target.sessionID)
            }
            if retiredControls.contains(where: {
                $0.sessionID == target.sessionID && $0.connectionID == connectionID && $0.leaseID == leaseID
            }) {
                throw ControlPacketError.retiredLease
            }
            throw RemoteError.controlDenied
        }
    }

    private typealias TerminalTarget = (
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID,
        session: any TerminalRemoteSession
    )

    private func terminalTarget(
        _ metadata: MessageMetadata,
        allowingAttachedPeer peer: PeerConnection? = nil
    ) throws -> TerminalTarget {
        guard let appModel,
              let workspaceRaw = metadata.workspaceID,
              let groupRaw = metadata.groupID,
              let tabRaw = metadata.tabID,
              let sessionRaw = metadata.sessionID else {
            throw CompanionCommandError.wrongTarget
        }
        let workspaceID = WorkspaceID(rawValue: workspaceRaw)
        let groupID = TabGroupID(rawValue: groupRaw)
        let tabID = TabID(rawValue: tabRaw)
        let sessionID = TerminalSessionID(rawValue: sessionRaw)
        guard let session = appModel.companionTerminalSession(sessionID) else {
            throw CompanionCommandError.wrongTarget
        }
        for currentWorkspace in appModel.store.workspaces {
            for currentGroup in currentWorkspace.orderedGroups {
                guard let currentTab = currentGroup.tabs.first(where: {
                    $0.terminalSession?.id == sessionID
                }) else { continue }
                let routeMatches = currentWorkspace.id == workspaceID
                    && currentGroup.id == groupID
                    && currentTab.id == tabID
                guard routeMatches || peer?.attachedSessions.contains(sessionID) == true else {
                    throw CompanionCommandError.wrongTarget
                }
                return (
                    currentWorkspace.id,
                    currentGroup.id,
                    currentTab.id,
                    sessionID,
                    session
                )
            }
        }
        throw CompanionCommandError.wrongTarget
    }

    private func publishOutput(
        _ output: TerminalRemoteOutput,
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        let target: TerminalTarget
        guard let session = appModel?.companionTerminalSession(sessionID) else { return }
        target = (workspaceID, groupID, tabID, sessionID, session)
        for peer in peersByConnection.values {
            if peer.attachingSessions[sessionID] != nil {
                var pending = peer.attachingSessions[sessionID, default: []]
                let bufferedBytes = pending.reduce(0) { $0 + $1.bytes.count }
                if bufferedBytes > 4 * 1_024 * 1_024 - output.bytes.count {
                    pending.removeAll(keepingCapacity: false)
                    peer.attachingOverflow.insert(sessionID)
                } else {
                    pending.append(output)
                }
                peer.attachingSessions[sessionID] = pending
            } else if peer.attachedSessions.contains(sessionID) {
                sendOutput(output, target: target, to: peer)
            }
        }
    }

    private func sendOutput(
        _ output: TerminalRemoteOutput,
        target: TerminalTarget,
        to peer: PeerConnection
    ) {
        send(
            .output(
                makeMetadata(
                    workspaceID: target.workspaceID,
                    groupID: target.groupID,
                    tabID: target.tabID,
                    sessionID: target.sessionID
                ),
                OutputParameters(
                    generation: output.generation,
                    sequence: output.sequence,
                    bytes: output.bytes
                )
            ),
            to: peer
        )
    }

    private func sendOutputAwaiting(
        _ output: TerminalRemoteOutput,
        target: TerminalTarget,
        to peer: PeerConnection
    ) async throws {
        try await requireApplicationChannel(peer).send(
            .output(
                makeMetadata(
                    workspaceID: target.workspaceID,
                    groupID: target.groupID,
                    tabID: target.tabID,
                    sessionID: target.sessionID
                ),
                OutputParameters(
                    generation: output.generation,
                    sequence: output.sequence,
                    bytes: output.bytes
                )
            ),
            destinationConnectionID: peer.connectionID,
            over: requireTransport()
        )
    }

    private func sendWorkspaceSnapshot(to peer: PeerConnection, requestID: UUID?) {
        guard let projection = encodedWorkspaceProjection(supportsConversations: peer.supportsConversations) else {
            return
        }
        sendWorkspaceSnapshot(projection, to: peer, requestID: requestID)
    }

    /// Builds and encodes the projection once for every peer that takes the same shape. Each peer
    /// used to get its own rebuild and its own JSON encode of identical bytes, on the main actor,
    /// for every change.
    private func encodedWorkspaceProjection(supportsConversations: Bool)
        -> (model: Data, includesConversations: Bool)? {
        guard let appModel else { return nil }
        do {
            return try appModel.companionProjectionModel(
                supportsConversations: supportsConversations,
                fits: { self.fitsOneWorkspacesMessage($0) })
        } catch {
            logger.error("Workspace projection encoding failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func fitsOneWorkspacesMessage(_ model: Data) -> Bool {
        // Base64 grows the model by a third, so only one near the limit needs encoding to find out.
        let limit = min(InnerMessageCodec.maximumBytes, AuthenticatedSender.maximumPlaintextBytes)
        if model.count / 3 * 4 + 1_024 < limit { return true }
        do {
            return try InnerMessageCodec.encode(.workspaces(
                makeMetadata(requestID: UUID()),
                WorkspacesParameters(generation: runtimeID, revision: workspaceRevision, model: model)
            )).count <= limit
        } catch {
            return false
        }
    }

    private func sendWorkspaceSnapshot(_ projection: (model: Data, includesConversations: Bool),
                                       to peer: PeerConnection, requestID: UUID?) {
        guard peer.applicationChannel != nil else { return }
        send(
            .workspaces(
                makeMetadata(requestID: requestID),
                WorkspacesParameters(generation: runtimeID, revision: workspaceRevision, model: projection.model)
            ),
            to: peer,
            // Positions the peer sends count in the list it has, not in one still queued for it.
            willDeliver: { [weak peer] in peer?.sawConversationTabs = projection.includesConversations }
        )
    }

    private func broadcastWorkspaceSnapshot() {
        let peers = peersByConnection.values.filter { $0.applicationChannel != nil }
        for (supportsConversations, group) in Dictionary(grouping: peers, by: \.supportsConversations) {
            guard let projection = encodedWorkspaceProjection(
                supportsConversations: supportsConversations) else { continue }
            for peer in group { sendWorkspaceSnapshot(projection, to: peer, requestID: nil) }
        }
    }

    private func send(_ message: InnerMessage, to peer: PeerConnection,
                      willDeliver: (@MainActor () -> Void)? = nil) {
        guard peersByConnection[peer.connectionID] === peer,
              let channel = peer.applicationChannel, let transport else { return }
        do {
            let cost = try InnerMessageCodec.encode(message).count
            let deliver = delivery(of: message, over: channel, transport, to: peer)
            try peer.outboundQueue.enqueue(cost: cost) {
                willDeliver?()
                await deliver()
            }
        } catch {
            logger.error("Companion outbound queue overflow: \(error.localizedDescription, privacy: .public)")
            Task { [weak self] in await self?.disconnectConnection(peer.connectionID) }
        }
    }

    private func delivery(of message: InnerMessage, over channel: SecureRelayChannel,
                          _ transport: any CompanionRelayTransport, to peer: PeerConnection)
        -> @MainActor () async -> Void {
        { [weak self] in
            do {
                try await channel.send(message, destinationConnectionID: peer.connectionID, over: transport)
            } catch {
                self?.logger.error(
                    "Companion message delivery failed: \(error.localizedDescription, privacy: .public)")
                await self?.disconnectConnection(peer.connectionID, drainOutbound: false)
            }
        }
    }

    // MARK: Conversations

    private func handleConversationTunnel(_ parameters: ConversationTunnelParameters, peer: PeerConnection) {
        guard peer.supportsConversations, peersByConnection[peer.connectionID] === peer else {
            logger.error("Ignored a conversation message from a peer that cannot use conversations.")
            return
        }
        let tunnel: CompanionConversationTunnel
        if let existing = peer.conversationTunnel {
            tunnel = existing
        } else {
            tunnel = CompanionConversationTunnel(
                connectionID: peer.connectionID, peerName: peer.peer.name,
                makeTransport: { [weak self] in self?.appModel?.makeCompanionConversationTransport() },
                allowsCreating: { [weak self] in self?.appModel?.offersNewCompanionConversations == true },
                deliver: { [weak self, weak peer] parameters in
                    guard let self, let peer else { throw CancellationError() }
                    try await self.sendWaiting(parameters, to: peer)
                })
            peer.conversationTunnel = tunnel
        }
        tunnel.handle(parameters)
    }

    /// Conversation output waits for room rather than overflowing the queue terminals also use.
    private func sendWaiting(_ parameters: ConversationTunnelParameters, to peer: PeerConnection) async throws {
        guard peersByConnection[peer.connectionID] === peer,
              let channel = peer.applicationChannel, let transport else { throw RemoteError.disconnected }
        let message = InnerMessage.conversationTunnel(makeMetadata(), parameters)
        try await peer.outboundQueue.enqueueWaiting(
            cost: try InnerMessageCodec.encode(message).count,
            operation: delivery(of: message, over: channel, transport, to: peer))
    }

    /// Runs outside the peer's inbound queue, so a slow conversation host never holds terminal
    /// input, and one at a time, so an attach the Companion gave up on cannot finish after the next.
    private func startConversationAttach(metadata: MessageMetadata, command: CommandParameters,
                                         peer: PeerConnection) throws {
        guard peer.supportsConversations else { throw CompanionCommandError.unsupportedOperation }
        guard let rawWorkspaceID = metadata.workspaceID, let rawGroupID = metadata.groupID else {
            throw CompanionCommandError.wrongTarget
        }
        guard command.payload.count <= 1_024 else { throw CompanionCommandError.invalidPayload }
        let payload: RemoteConversationAttachPayload
        do { payload = try JSONDecoder().decode(RemoteConversationAttachPayload.self, from: command.payload) }
        catch { throw CompanionCommandError.invalidPayload }
        guard peer.attachTasks.count < 16 else { throw RemoteError.messageTooLarge }
        let previous = peer.attachTail
        let taskID = UUID()
        let tabID = metadata.tabID.map { TabID(rawValue: $0) }
        let task = Task { [weak self, weak peer] in
            await previous?.value
            guard let self, let peer else { return }
            defer { peer.attachTasks[taskID] = nil }
            guard !Task.isCancelled else { return }
            await self.attachConversation(
                payload, requestID: metadata.requestID, workspaceID: WorkspaceID(rawValue: rawWorkspaceID),
                groupID: TabGroupID(rawValue: rawGroupID), tabID: tabID, peer: peer)
        }
        peer.attachTasks[taskID] = task
        peer.attachTail = task
    }

    private func attachConversation(_ payload: RemoteConversationAttachPayload, requestID: UUID?,
                                    workspaceID: WorkspaceID, groupID: TabGroupID, tabID: TabID?,
                                    peer: PeerConnection) async {
        let isCurrent: () -> Bool = { [weak self, weak peer] in
            guard let self, let peer else { return false }
            return self.peersByConnection[peer.connectionID] === peer
        }
        do {
            guard let appModel else { throw RemoteError.offline }
            let result = try await appModel.attachCompanionConversation(
                workspaceID: workspaceID, groupID: groupID, tabID: tabID, payload: payload,
                isCurrent: isCurrent)
            workspaceRevision &+= 1
            send(.commandResult(
                makeMetadata(requestID: requestID),
                CommandResultParameters(succeeded: true, result: try JSONEncoder().encode(result))), to: peer)
            broadcastWorkspaceSnapshot()
        } catch {
            guard isCurrent(), !(error is CancellationError) else { return }
            logger.error("Conversation attach failed: \(error.localizedDescription, privacy: .public)")
            let code = (error as? CompanionCommandError)?.code
                ?? (error is CompanionConversationAttachError ? "conversation_unavailable" : "command_failed")
            send(.commandResult(
                makeMetadata(requestID: requestID),
                CommandResultParameters(succeeded: false, errorCode: code,
                                        errorMessage: error.localizedDescription)), to: peer)
        }
    }

    private func scheduleLeaseExpiry(_ lease: ControllerLease, target: TerminalTarget) {
        leaseExpiryTasks[target.sessionID]?.cancel()
        let delay = max(0, lease.expiresAt.timeIntervalSinceNow)
        leaseExpiryTasks[target.sessionID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            var state = self.leases[target.sessionID] ?? ControllerLeaseState()
            guard !state.authorizes(
                leaseID: lease.leaseID,
                connectionID: lease.connectionID,
                now: lease.expiresAt
            ) else { return }
            self.clearLease(sessionID: target.sessionID)
            self.broadcastControlState(target: target)
        }
        updateControllerPresentation()
    }

    private func retireControl(sessionID: TerminalSessionID) {
        guard let lease = leases[sessionID]?.lease,
              !retiredControls.contains(where: { $0.leaseID == lease.leaseID }) else { return }
        retiredControls.append(RetiredControl(sessionID: sessionID,
                                             connectionID: lease.connectionID, leaseID: lease.leaseID))
        if retiredControls.count > 128 { retiredControls.removeFirst(retiredControls.count - 128) }
    }

    private func clearLease(sessionID: TerminalSessionID) {
        retireControl(sessionID: sessionID)
        leases[sessionID] = ControllerLeaseState()
        leaseExpiryTasks.removeValue(forKey: sessionID)?.cancel()
        // No device sizes the terminal now. A pause kept on this Mac is not "Sized by" anyone.
        appModel?.companionTerminalSession(sessionID)?.setRemoteControllerName(nil)
        appModel?.companionTerminalSession(sessionID)?.setRemoteControllerActive(locallyPausedSessions.contains(sessionID))
        updateControllerPresentation()
    }

    private func broadcastControlState(target: TerminalTarget) {
        let lease = leases[target.sessionID]?.lease
        let geometry = target.session.remoteGeometry
        for peer in peersByConnection.values
        where peer.applicationChannel != nil && peer.attachedSessions.contains(target.sessionID) {
            send(
                .controlState(
                    makeMetadata(
                        workspaceID: target.workspaceID,
                        groupID: target.groupID,
                        tabID: target.tabID,
                        sessionID: target.sessionID
                    ),
                    ControlStateParameters(
                        controllerConnectionID: lease?.connectionID,
                        leaseID: lease?.leaseID,
                        expiresAt: lease?.expiresAt,
                        generation: geometry.generation,
                        columns: geometry.columns,
                        rows: geometry.rows
                    )
                ),
                to: peer
            )
        }
    }

    private func updateControllerPresentation() {
        remoteControllers = leases.compactMap { sessionID, state in
            guard let lease = state.lease,
                  let connection = peersByConnection[lease.connectionID] else {
                return nil
            }
            return CompanionRemoteController(sessionID: sessionID, deviceName: connection.peer.name)
        }
    }

    private func revokePeer(_ peer: PairedPeer) async {
        guard let registry = pairingRegistry else { return }
        pairedDeviceError = nil
        let generation = connectionFence.generation
        let worker = usesWorkerRelay
        do {
            if worker {
                guard let link = workerLink, let target = peer.workerEndpointID else {
                    throw RemoteError.disconnected
                }
                try await makeWorkerClient(link.relay).revoke(account: link.account, key: link.approverRoute,
                                                             targetEndpointID: target)
            }
            _ = try await registry.revoke(deviceID: peer.deviceID)
        } catch {
            if connectionFence.generation == generation { pairedDeviceError = error.localizedDescription }
            return
        }
        guard connectionFence.generation == generation else { return }
        pairedPeers.removeAll { $0.deviceID == peer.deviceID }
        if !worker {
            notificationGrants.removeValue(forKey: peer.deviceID)
            do { try await notificationGrantStore.remove(deviceID: peer.deviceID) }
            catch { logger.error("Notification grant cleanup failed: \(error.localizedDescription, privacy: .public)") }
            do { try await pushJournalStore.remove(deviceID: peer.deviceID) }
            catch { logger.error("Push journal cleanup failed: \(error.localizedDescription, privacy: .public)") }
        }
        let connections = peersByConnection.values.filter { $0.peer.deviceID == peer.deviceID }
        for connection in connections {
            await disconnectConnection(connection.connectionID)
        }
    }

    private func removeConnection(_ connectionID: UUID, cancelWorkQueues: Bool = true) {
        if cancelWorkQueues {
            workQueues.removeValue(forKey: connectionID)?.cancel()
        }
        let interruptedPairingApproval = pairingApprovalConnectionID == connectionID
        if interruptedPairingApproval {
            cancelPendingPairingApproval()
            Task { [weak self] in await self?.resumePairingModeAfterAttempt() }
        }
        let removedPeer = peersByConnection.removeValue(forKey: connectionID)
        removedPeer?.browserSessions.closeAll()
        if let removedPeer { endConversationWork(of: removedPeer) }
        var affectedSessions = removedPeer?.attachedSessions ?? []
        if let removedPeer {
            affectedSessions.formUnion(removedPeer.attachingSessions.keys)
        }
        imageAssembler.cancel(connectionID: connectionID)
        closeConfirmations.cancel(connectionID: connectionID)
        guard removedPeer != nil else { return }
        if cancelWorkQueues { removedPeer?.outboundQueue.cancel() }
        let controlledSessions = leases.compactMap { sessionID, state in
            state.lease?.connectionID == connectionID ? sessionID : nil
        }
        for sessionID in controlledSessions {
            clearLease(sessionID: sessionID)
            if let route = routesBySession[sessionID],
               let session = appModel?.companionTerminalSession(sessionID) {
                broadcastControlState(target: (
                    route.workspaceID, route.groupID, route.tabID, sessionID, session
                ))
            }
        }
        for sessionID in affectedSessions { updateRemoteCapture(sessionID: sessionID) }
    }

    private func endConversationWork(of peer: PeerConnection) {
        peer.conversationTunnel?.tearDown()
        for task in peer.attachTasks.values { task.cancel() }
        peer.attachTasks.removeAll()
    }

    private func removeWorkerPeer(_ connectionID: UUID) {
        // The relay still expects a disposition for every queued delivery on this socket.
        peersByConnection[connectionID]?.outboundQueue.cancel()
        removeConnection(connectionID, cancelWorkQueues: false)
    }

    private func disconnectConnection(
        _ connectionID: UUID,
        drainOutbound: Bool = true
    ) async {
        if usesWorkerRelay {
            removeWorkerPeer(connectionID)
            return
        }
        // This method normally runs on the connection's own serial queue. Cancelling that queue
        // before the relay request would cancel this task too, leaving the rejected socket open.
        // Remove trust and leases immediately, then stop the drained queue after the best-effort
        // physical disconnect has completed.
        let inboundQueue = workQueues.removeValue(forKey: connectionID)
        let outboundQueue = peersByConnection[connectionID]?.outboundQueue
        removeConnection(connectionID, cancelWorkQueues: false)
        if drainOutbound {
            await outboundQueue?.cancelAndWaitForCurrentOperation()
        }
        defer {
            inboundQueue?.cancel()
            if !drainOutbound { outboundQueue?.cancel() }
        }
        guard let httpClient, let tokenManager, let hostID = identity?.hostID else { return }
        do {
            let token = try await tokenManager.accessToken()
            try await httpClient.disconnectPeer(
                hostID: hostID,
                connectionID: connectionID,
                bearer: token
            )
        } catch {
            logger.notice("Relay peer disconnect failed after local revocation: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func clearConnectedPeers() {
        let affectedSessions = Set(peersByConnection.values.flatMap {
            Array($0.attachedSessions) + Array($0.attachingSessions.keys)
        })
        for queue in workQueues.values { queue.cancel() }
        workQueues.removeAll()
        cancelPendingPairingApproval()
        for peer in peersByConnection.values {
            endConversationWork(of: peer)
            peer.outboundQueue.cancel()
            peer.browserSessions.closeAll()
        }
        peersByConnection.removeAll()
        for sessionID in Array(leases.keys) { clearLease(sessionID: sessionID) }
        for sessionID in affectedSessions {
            appModel?.companionTerminalSession(sessionID)?.setRemoteCaptureEnabled(false)
        }
    }

    private func updateRemoteCapture(sessionID: TerminalSessionID) {
        let needed = peersByConnection.values.contains {
            $0.attachedSessions.contains(sessionID) || $0.attachingSessions[sessionID] != nil
        }
        appModel?.companionTerminalSession(sessionID)?.setRemoteCaptureEnabled(needed)
    }

    private func cancelPendingPairingApproval() {
        guard let prompt = pendingPairing,
              let continuation = approvalContinuations.removeValue(forKey: prompt.id) else {
            pendingPairing = nil
            pairingApprovalConnectionID = nil
            pairingApprovalGeneration = nil
            return
        }
        pendingPairing = nil
        pairingApprovalConnectionID = nil
        pairingApprovalGeneration = nil
        continuation.resume(returning: false)
    }

    private func transportEnded(error: Error?, generation: UUID) {
        Self.connectionLogger.error(
            "host transport ended: \(error?.localizedDescription ?? "closed", privacy: .public)")
        // Below the fence: an old transport finishing after its replacement started would
        // otherwise log a close that did not end the connection anyone is using.
        guard connectionFence.accepts(generation) else { return }
        reauthenticationTask?.cancel()
        reauthenticationTask = nil
        let reason = error?.localizedDescription ?? "closed"
        Task { await CompanionConnectionLog.shared.record(
            category: "connection", "transport ended", detail: reason) }
        cancelPairing()
        transportTask = nil
        transport = nil
        workerLink = nil
        pairedDeviceError = nil
        tokenManager = nil
        httpClient = nil
        relayAcknowledgedExpiry = nil
        clearConnectedPeers()
        if let error { status = .failed(error.localizedDescription) }
        else { status = .disconnected }
        scheduleReconnect()
    }

    /// Re-presents a current access token so the relay keeps this host connection alive. The relay
    /// expires a connection with the token it was opened on, so an idle Mac was dropped and had to
    /// reconnect on the token's schedule.
    private func keepAuthenticationCurrent(transport: RelayWebSocketClient,
                                           manager: RelayTokenManager,
                                           generation: UUID) async {
        while !Task.isCancelled {
            // The relay's own expiry, not the local token's. A refresh the relay did not accept
            // leaves this where it was, so the wait shortens by itself and the refresh is tried
            // again before the connection the relay is still counting down runs out. Scheduling
            // against the local expiry instead slept past it: the token had moved on, the relay
            // had not, and the socket closed at a time nothing was waiting for.
            let expiry: Date
            if let acknowledged = relayAcknowledgedExpiry { expiry = acknowledged }
            else { expiry = await manager.accessExpiry() }
            let lead = RelayTokenManager.refreshMargin + 60
            let sleepFor = max(30, expiry.timeIntervalSinceNow - lead)
            do { try await Task.sleep(for: .seconds(sleepFor)) }
            catch { return }
            guard !Task.isCancelled, connectionFence.accepts(generation) else { return }
            do { try await transport.reauthenticate(accessToken: try await manager.accessToken()) }
            catch {
                guard !Task.isCancelled, connectionFence.accepts(generation) else { return }
                if error is KeychainError || error is KeychainInteractionPolicyError {
                    logger.error("Companion credentials unavailable during refresh: \(error.localizedDescription, privacy: .public)")
                    requireSignIn(.credentialsUnavailable, generation: generation)
                    return
                }
                if Self.isAuthenticationFailure(error) {
                    requireSignIn(.authorizationRejected, generation: generation)
                    return
                }
                Self.connectionLogger.error("Relay authentication refresh failed; retrying before expiry.")
                await CompanionConnectionLog.shared.record(
                    category: "connection", "authentication refresh failed", detail: "retrying before expiry")
            }
        }
    }

    private static func isAuthenticationFailure(_ error: Error) -> Bool {
        guard let error = error as? RemoteError else { return false }
        switch error {
        case .authenticationRequired, .authenticationRevoked: return true
        default: return false
        }
    }

    private func requireSignIn(_ reason: CompanionSignInRequirement, generation: UUID, allowSignIn: Bool = false) {
        guard connectionFence.accepts(generation) else { return }
        let connectionEnabled = configuration.connectionEnabled
        disconnect()
        // Keep the user's connection preference so the next launch can explain the
        // missing sign-in too. This attempt ends without scheduling another retry.
        configuration.connectionEnabled = connectionEnabled
        tokenManager = nil
        httpClient = nil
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
            await self.connectConfiguredRelay()
        }
    }

    private func requireConnectionGeneration(_ generation: UUID) throws {
        guard connectionFence.accepts(generation) else { throw CancellationError() }
    }

    private func createPairingTicket() async {
        guard isPairingModeActive else { return }
        do {
            _ = try await makePairingTicket()
        } catch is CancellationError {
            return
        } catch {
            cancelPairing()
            status = .failed(error.localizedDescription)
        }
    }

    private func makePairingTicket() async throws -> PairingTicket {
        guard status == .connected, let identity, let registry = pairingRegistry,
              let endpoint = try configuration.loadAuthReference()?.relay,
              let pairingModeID else {
            throw RemoteError.disconnected
        }
        let issuedAt = now()
        let ticket = try await registry.begin(
            relay: endpoint,
            hostID: identity.hostID,
            hostName: Host.current().localizedName ?? channel.displayName,
            hostPublicKey: identity.agreementKey.publicKey,
            now: issuedAt,
            lifetime: CompanionPairingRotation.ticketLifetime,
            seriesID: pairingModeID,
            retainsPreviousTickets: true
        )
        guard isPairingModeActive, self.pairingModeID == pairingModeID else {
            await registry.cancel(ticketID: ticket.ticketID)
            throw CancellationError()
        }
        activeTicket = ticket
        pairingQRCode = try Self.qrImage(for: ticket.qrURL(scheme: channel == .production ? "myterm-companion" : "myterm-companion-dev"))
        pairingRefreshesAt = issuedAt.addingTimeInterval(
            CompanionPairingRotation.rotationInterval
        )
        pairingExpiresAt = ticket.expiresAt
        schedulePairingRotation(for: ticket)
        return ticket
    }

    private func schedulePairingRotation(for ticket: PairingTicket) {
        guard isPairingModeActive, pendingPairing == nil,
              activeTicket?.ticketID == ticket.ticketID else { return }
        pairingRotation.schedule(
            ticketID: ticket.ticketID,
            delay: max(
                0,
                (pairingRefreshesAt ?? now()).timeIntervalSince(now())
            )
        ) { [weak self] ticketID in
            await self?.rotatePairingTicket(ticketID: ticketID)
        }
    }

    private func rotatePairingTicket(ticketID: UUID) async {
        guard isPairingModeActive, pendingPairing == nil,
              activeTicket?.ticketID == ticketID else { return }
        await createPairingTicket()
    }

    private func suspendPairingDisplayForApproval() {
        pairingRotation.cancel()
        activeTicket = nil
        pairingQRCode = nil
        pairingRefreshesAt = nil
        pairingExpiresAt = nil
    }

    private func resumePairingModeAfterAttempt() async {
        guard isPairingModeActive, pendingPairing == nil, status == .connected else { return }
        if let activeTicket, activeTicket.expiresAt > now() {
            schedulePairingRotation(for: activeTicket)
        } else {
            await createPairingTicket()
        }
    }

    private func publishPushNotification(
        _ report: AgentActivityReport,
        workspaceID: WorkspaceID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        guard let identity,
              let relay = httpClient?.endpoint,
              let workspace = appModel?.store.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.allTabs.first(where: { $0.id == tabID }) else { return }
        let grants = notificationGrants
        Task {
            for (deviceID, grant) in grants {
                let eventID = UUID()
                do {
                    let timestamp = Int64(Date.now.timeIntervalSince1970)
                    let title = report.activity == .awaitingInput
                        ? "Agent is waiting for you"
                        : "Agent finished"
                    let plaintext = try PushNotificationPlaintext(
                        title: title,
                        body: "\(workspace.title): \(tab.customTitle ?? "Terminal")",
                        hostID: identity.hostID,
                        workspaceID: workspaceID.rawValue,
                        tabID: tabID.rawValue,
                        sessionID: sessionID.rawValue
                    )
                    let context = PushNotificationContext(
                        gatewayOrigin: grant.gatewayOrigin,
                        relayOrigin: relay,
                        hostID: identity.hostID,
                        grantID: grant.grantID,
                        recipientID: grant.recipientID,
                        eventID: eventID,
                        timestamp: timestamp
                    )
                    let recipient = try P256.KeyAgreement.PublicKey(
                        x963Representation: grant.recipientEncryptionPublicKey
                    )
                    let request = try PushNotificationCrypto.seal(
                        plaintext,
                        context: context,
                        recipientPublicKey: recipient,
                        senderAgreementKey: identity.agreementKey,
                        senderSigningKey: identity.notificationSigningKey
                    )
                    try await pushJournalStore.append(
                        CompanionPushJournalEntry(deviceID: deviceID, request: request)
                    )
                    let client = PushGatewayClient(endpoint: grant.gatewayOrigin, secrets: secrets)
                    _ = try await client.publish(request, grant: grant)
                    try await pushJournalStore.remove(eventID: request.eventID)
                } catch RemoteError.server(status: 409) {
                    do { try await pushJournalStore.remove(eventID: eventID) }
                    catch { logger.error("Push journal cleanup failed: \(error.localizedDescription, privacy: .public)") }
                } catch {
                    // The encrypted request remains in the bounded journal for the next connection.
                    logger.notice("Push delivery deferred: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    private func retryPushJournal() async {
        let entries: [CompanionPushJournalEntry]
        do { entries = try await pushJournalStore.entries() }
        catch {
            logger.error("Push journal load failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        for entry in entries {
            guard let grant = notificationGrants[entry.deviceID] else {
                do { try await pushJournalStore.remove(eventID: entry.request.eventID) }
                catch { logger.error("Push journal cleanup failed: \(error.localizedDescription, privacy: .public)") }
                continue
            }
            do {
                let client = PushGatewayClient(endpoint: grant.gatewayOrigin, secrets: secrets)
                _ = try await client.publish(entry.request, grant: grant)
                try await pushJournalStore.remove(eventID: entry.request.eventID)
            } catch RemoteError.server(status: 409) {
                do { try await pushJournalStore.remove(eventID: entry.request.eventID) }
                catch { logger.error("Push journal cleanup failed: \(error.localizedDescription, privacy: .public)") }
            } catch {
                logger.notice("Deferred push remains queued: \(error.localizedDescription, privacy: .public)")
                continue
            }
        }
    }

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

    private func makeMetadata(
        requestID: UUID? = nil,
        workspaceID: WorkspaceID? = nil,
        groupID: TabGroupID? = nil,
        tabID: TabID? = nil,
        sessionID: TerminalSessionID? = nil
    ) -> MessageMetadata {
        MessageMetadata(
            requestID: requestID,
            hostID: identity?.hostID ?? RelayFrame.broadcastDestination,
            runtimeID: runtimeID,
            sessionID: sessionID?.rawValue,
            workspaceID: workspaceID?.rawValue,
            groupID: groupID?.rawValue,
            tabID: tabID?.rawValue
        )
    }

    private func requireTransport() throws -> any CompanionRelayTransport {
        guard let transport else { throw RemoteError.disconnected }
        return transport
    }

    private func requireApplicationChannel(_ peer: PeerConnection) throws -> SecureRelayChannel {
        guard let channel = peer.applicationChannel else { throw RemoteError.wrongPeer }
        return channel
    }

    private static func qrImage(for url: URL) throws -> NSImage {
        try qrImage(for: url.absoluteString)
    }

    private static func qrImage(for text: String) throws -> NSImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else {
            throw RemoteError.invalidMessage
        }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        return image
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
