import CryptoKit
import Foundation
import MyTermRemote

struct CompanionWorkerLink: Codable, Sendable {
    let relay: RelayEndpoint
    let accountID: UUID
    let approverSeed: Data
    let routeSeed: Data
    var anchor: String?

    var account: CloudflareRelayAccount {
        get throws {
            guard let anchor else { throw RemoteError.authenticationRequired }
            return try CloudflareRelayAccount(id: accountID, anchor: anchor)
        }
    }

    var approver: Curve25519.Signing.PrivateKey {
        get throws { try Curve25519.Signing.PrivateKey(rawRepresentation: approverSeed) }
    }

    var approverRoute: CloudflareRelayEndpointKey {
        get throws { try CloudflareRelayEndpointKey(rawRepresentation: approverSeed) }
    }

    /// The GUI owns this relay projection key. The Rust authority keeps its own canonical key.
    var serverRoute: CloudflareRelayEndpointKey {
        get throws { try CloudflareRelayEndpointKey(rawRepresentation: routeSeed) }
    }
}

struct DeploymentCredentialAccount: Sendable {
    let anchor: String
    let credentials: [EnrollmentCredentialSummary]
}

actor CompanionWorkerLinkStore {
    private let secrets: any SecretStore
    private let authorityDirectory: URL
    private var enrollmentWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(secrets: any SecretStore, authorityDirectory: URL) {
        self.secrets = secrets
        self.authorityDirectory = authorityDirectory
    }

    func load(relay: RelayEndpoint, accountID: UUID) throws -> CompanionWorkerLink? {
        guard let data = try secrets.read(account: partition(relay: relay, accountID: accountID)) else { return nil }
        let link = try JSONDecoder().decode(CompanionWorkerLink.self, from: data)
        guard link.relay == relay, link.accountID == accountID else { throw RemoteError.wrongPeer }
        _ = try link.approverRoute
        _ = try link.serverRoute
        return link
    }

    func prepare(relay: RelayEndpoint, accountID: UUID, authorityExecutable: URL) async throws -> CompanionWorkerLink {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        var link: CompanionWorkerLink
        if let saved = try load(relay: relay, accountID: accountID) {
            link = saved
        } else {
            link = CompanionWorkerLink(relay: relay, accountID: accountID,
                approverSeed: Curve25519.Signing.PrivateKey().rawRepresentation,
                routeSeed: CloudflareRelayEndpointKey().rawRepresentation)
            try save(link)
        }
        try FileManager.default.createDirectory(at: authorityDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let authority = enrollmentAuthority(partition: partition, executable: authorityExecutable)
        let binding = try await authority.bootstrap(firstClient: link.approver)
        guard link.anchor == nil || link.anchor == binding.anchor else { throw RemoteError.wrongPeer }
        let membership = try EnrollmentMembershipStore(secrets: secrets, binding: binding,
                                                       pinnedAnchor: link.anchor ?? binding.anchor)
        _ = try await membership.refresh(from: authority)
        try Task.checkCancellation()
        link.anchor = binding.anchor
        try save(link)
        return link
    }

    func deploymentCredentials(
        relay: RelayEndpoint, accountID: UUID, executable: URL
    ) async throws -> DeploymentCredentialAccount {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let (_, _, binding, membership) = try await deploymentContext(
            relay: relay, accountID: accountID, partition: partition, executable: executable
        )
        let credentials = try await membership.credentials()
        return DeploymentCredentialAccount(anchor: binding.anchor,
                                           credentials: credentials.filter { $0.credential.mode == .reusable })
    }

    func exportDeploymentCredential(
        relay: RelayEndpoint, accountID: UUID, executable: URL, lifetimeSeconds: Int64, destination: URL
    ) async throws -> ServerEnrollmentCredential {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let (link, authority, binding, _) = try await deploymentContext(
            relay: relay, accountID: accountID, partition: partition, executable: executable
        )
        return try await authority.exportDeploymentCredential(
            signedBy: link.approver, binding: binding, pinnedAnchor: link.account.anchor,
            lifetimeSeconds: lifetimeSeconds, to: destination
        )
    }

    func revokeDeploymentCredential(
        _ credentialID: String, relay: RelayEndpoint, accountID: UUID, executable: URL
    ) async throws {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let (link, authority, binding, _) = try await deploymentContext(
            relay: relay, accountID: accountID, partition: partition, executable: executable
        )
        let signer = try link.approver
        let request = ManageServerEnrollment(account: binding.anchor, actor: EnrollmentSigningIdentity(signer.publicKey),
                                            change: .revokeCredential(credentialID))
        _ = try await authority.manage(SignedAccountEnrollment(request, signer: signer))
    }

    private func deploymentContext(
        relay: RelayEndpoint, accountID: UUID, partition: String, executable: URL
    ) async throws -> (CompanionWorkerLink, LocalEnrollmentAuthorityClient, EnrollmentAccountBinding, EnrollmentMembershipStore) {
        guard let link = try load(relay: relay, accountID: accountID) else { throw RemoteError.authenticationRequired }
        let anchor = try link.account.anchor
        let authority = enrollmentAuthority(partition: partition, executable: executable)
        let binding = try await authority.savedBinding(pinnedAnchor: anchor)
        let membership = try EnrollmentMembershipStore(secrets: secrets, binding: binding, pinnedAnchor: anchor)
        _ = try await membership.refresh(from: authority)
        return (link, authority, binding, membership)
    }

    // The membership cache stores a single checkpoint per account. Hold the turn across
    // the native calls even though the actor can run other work while they are in flight.
    private func waitForEnrollmentTurn(_ partition: String) async {
        if enrollmentWaiters[partition] == nil {
            enrollmentWaiters[partition] = []
        } else {
            await withCheckedContinuation { enrollmentWaiters[partition, default: []].append($0) }
        }
    }

    private func finishEnrollmentTurn(_ partition: String) {
        if let next = enrollmentWaiters[partition]?.first {
            enrollmentWaiters[partition]?.removeFirst()
            next.resume()
        } else {
            enrollmentWaiters[partition] = nil
        }
    }

    private func enrollmentAuthority(partition: String, executable: URL) -> LocalEnrollmentAuthorityClient {
        let directory = authorityDirectory.appendingPathComponent(partition, isDirectory: true)
        return LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: directory)
    }

    private func save(_ link: CompanionWorkerLink) throws {
        try secrets.write(try JSONEncoder().encode(link),
                          account: partition(relay: link.relay, accountID: link.accountID))
    }

    private func partition(relay: RelayEndpoint, accountID: UUID) -> String {
        let account = accountID.uuidString.lowercased()
        let digest = SHA256.hash(data: Data("\(relay.canonicalOrigin)\n\(account)".utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "worker-link-v1-\(digest)"
    }
}
