import Foundation
import MyTermRemote
import Observation
import OSLog
import WebKit

@MainActor
public final class BrowserSignInLease {
    private var release: (@MainActor @Sendable () -> Void)?
    init(release: @escaping @MainActor @Sendable () -> Void) { self.release = release }

    public func close() {
        release?()
        release = nil
    }

    deinit {
        if let release { Task { @MainActor in release() } }
    }
}

@Observable @MainActor
public final class BrowserSignIns {
    private let anchor: String
    private let accountID: UUID
    private let clientID: String
    private let relay: RelayEndpoint
    let secrets: any SecretStore
    private var sessions: [ObjectIdentifier: BrowserStoreSession] = [:]
    private(set) var active = true
    private(set) var verified = false
    private(set) var epoch = UUID()
    struct Recovery: Identifiable {
        let id: UUID
        let server: String
        let reason: RecoveryReason
    }
    var recoveries: [String: Recovery] = [:]
    func recover(_ request: Recovery, useShared: Bool = false) async throws {
        guard let session = sessions.values.first(where: {
            $0.profile == request.id && $0.serverID == request.server
        }) else { throw SharingFailure.disabled }
        try await session.recover(request.reason, useShared: useShared)
    }

    var problem: String?
    var pairing: Task<Void, Never>?

    public convenience init(anchor: String, accountID: UUID, clientID: String, relay: RelayEndpoint) {
        let secrets = KeychainSecretStore(service: (Bundle.main.bundleIdentifier ?? "MyTerm") + ".browser-sign-ins",
                                          authenticationUI: .fail)
        self.init(anchor: anchor, accountID: accountID, clientID: clientID, relay: relay, secrets: secrets)
    }

    init(anchor: String, accountID: UUID, clientID: String, relay: RelayEndpoint, secrets: any SecretStore) {
        self.anchor = anchor
        self.accountID = accountID
        self.clientID = clientID
        self.relay = relay
        self.secrets = secrets
        refreshTrust()
    }

    func refreshTrust() {
        do {
            verified = try active && BrowserTrust.hasTrust(anchor: anchor, accountID: accountID,
                                                           clientID: clientID, secrets: secrets)
        } catch {
            verified = false
            problem = "Unlock this device to use shared sign-ins."
        }
    }

    func trust(serverID: String, key: AccountLayoutKey) -> BrowserTrust {
        BrowserTrust(anchor: anchor, accountID: accountID, serverID: serverID,
                     clientID: clientID, relay: relay, layoutKey: key, secrets: secrets)
    }

    func publishBeforeGrant() async throws {
        await verifiedNow()
        guard active, verified, !sessions.values.contains(where: { $0.publicationFailed }) else {
            throw SharingFailure.changed
        }
    }

    func verifiedNow() async {
        refreshTrust()
        guard active, verified else { return }
        for session in Array(sessions.values) { await session.refresh() }
    }

    func reset() throws {
        epoch = UUID()
        pairing?.cancel()
        pairing = nil
        verified = false
        recoveries.removeAll()
        for session in sessions.values { session.invalidate() }
        try BrowserTrust.forget(anchor: anchor, accountID: accountID, clientID: clientID, secrets: secrets)
    }

    public func stop() {
        active = false
        epoch = UUID()
        pairing?.cancel()
        pairing = nil
        for session in sessions.values { session.stop() }
        sessions.removeAll()
    }

    public func signOut() {
        stop()
        do { try reset() } catch {
            Logger(subsystem: "MyTerm", category: "Browser").error("Could not remove local browser verification.")
            problem = "Couldn’t remove browser verification from Keychain."
        }
    }

    public func connect(store: WKWebsiteDataStore, profile: UUID, serverID: String,
                        client: AccountServerClient, virtual: Bool, originScope: UUID? = nil,
                        allowed: @escaping @MainActor () -> Bool) async -> BrowserSignInLease? {
        guard active else { return nil }
        let id = ObjectIdentifier(store.httpCookieStore)
        let session = sessions[id] ?? BrowserStoreSession(owner: self, store: store.httpCookieStore,
            profile: profile, serverID: serverID, channel: client, virtual: virtual, originScope: originScope,
            storeID: store.identifier ?? UUID())
        guard session.profile == profile, session.serverID == serverID else { return nil }
        sessions[id] = session
        let token = UUID()
        session.users[token] = allowed
        let lease = BrowserSignInLease { [weak self, weak session] in
            guard let self, let session, self.sessions[id] === session else { return }
            session.users[token] = nil
            if session.users.isEmpty {
                session.stop()
                self.sessions[id] = nil
            }
        }
        refreshTrust()
        if verified { await session.beforeNavigation() }
        guard !Task.isCancelled, active else { lease.close(); return nil }
        return lease
    }
}
