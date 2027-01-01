import CryptoKit
import Foundation
import MyTermRemote
import os

struct CompanionWorkerLink: Codable, Sendable {
    let relay: RelayEndpoint
    let accountID: UUID
    let approverSeed: Data
    var anchor: String?
    var directoryAgreementSeed: Data?
    var directoryAgreementOperation: UUID?
    /// Set on a Mac that joined an account another machine holds: its key is an ordinary
    /// client's and it keeps no authority.
    var joined: Bool?
    /// The server that approved this Mac, and so the one that approves other devices.
    var approverName: String?

    var isJoined: Bool { joined == true }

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

    var directoryAgreementKey: P256.KeyAgreement.PrivateKey? {
        get throws {
            guard let directoryAgreementSeed else { return nil }
            return try P256.KeyAgreement.PrivateKey(rawRepresentation: directoryAgreementSeed)
        }
    }
}

struct DeploymentCredentialAccount: Sendable {
    let anchor: String
    let credentials: [EnrollmentCredentialSummary]
}

actor CompanionWorkerLinkStore {
    private let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "deployment-credentials")
    private let secrets: any SecretStore
    private let authorityDirectory: URL
    private var enrollmentWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(secrets: any SecretStore, authorityDirectory: URL) {
        self.secrets = secrets
        self.authorityDirectory = authorityDirectory
    }

    /// The authority folder of an account, which the account's server uses in place.
    func authorityStateDirectory(relay: RelayEndpoint, accountID: UUID) -> URL {
        authorityDirectory.appendingPathComponent(partition(relay: relay, accountID: accountID), isDirectory: true)
    }

    func load(relay: RelayEndpoint, accountID: UUID) throws -> CompanionWorkerLink? {
        guard let data = try secrets.read(account: partition(relay: relay, accountID: accountID)) else { return nil }
        let link = try JSONDecoder().decode(CompanionWorkerLink.self, from: data)
        guard link.relay == relay, link.accountID == accountID else { throw RemoteError.wrongPeer }
        _ = try link.approverRoute
        return link
    }

    func prepare(relay: RelayEndpoint, accountID: UUID, authorityExecutable: URL) async throws -> CompanionWorkerLink {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        var link: CompanionWorkerLink
        // A join that the account no longer knows is not a founder's identity.
        if let saved = try load(relay: relay, accountID: accountID), !saved.isJoined {
            link = saved
        } else {
            link = CompanionWorkerLink(relay: relay, accountID: accountID,
                approverSeed: Curve25519.Signing.PrivateKey().rawRepresentation)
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

    /// Keeps what a Mac was admitted with. It replaces whatever was saved for the account.
    func saveJoined(relay: RelayEndpoint, accountID: UUID, anchor: String, signingKey: Curve25519.Signing.PrivateKey,
                    agreementKey: P256.KeyAgreement.PrivateKey, approverName: String?) throws {
        try save(CompanionWorkerLink(relay: relay, accountID: accountID, approverSeed: signingKey.rawRepresentation,
                                     anchor: anchor, directoryAgreementSeed: agreementKey.rawRepresentation,
                                     joined: true, approverName: approverName))
    }

    func recordEstablishedRelayLocation(_ link: CompanionWorkerLink, executable: URL) async throws {
        let partition = partition(relay: link.relay, accountID: link.accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let account = try link.account
        let authority = enrollmentAuthority(partition: partition, executable: executable)
        let binding = try await authority.savedBinding(pinnedAnchor: account.anchor)
        let signer = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        if let receipt = try await authority.relayLocation(binding: binding, pinnedAnchor: account.anchor) {
            let location = try receipt.verify(EnrollmentRelayLocation.self, signer: signer)
            guard location.relayOrigin == link.relay.canonicalOrigin,
                  location.relayAccountId == link.accountID.uuidString.lowercased() else {
                throw RemoteError.wrongPeer
            }
        } else {
            _ = try await authority.initializeRelayLocation(relay: link.relay, relayAccountID: link.accountID,
                signedBy: link.approver, binding: binding, pinnedAnchor: account.anchor)
        }
        try await registerFounderDirectoryKey(link: link, authority: authority, binding: binding)
    }

    private func registerFounderDirectoryKey(link: CompanionWorkerLink, authority: LocalEnrollmentAuthorityClient,
                                             binding: EnrollmentAccountBinding) async throws {
        guard var saved = try load(relay: link.relay, accountID: link.accountID), saved.anchor == binding.anchor,
              saved.approverSeed == link.approverSeed else { throw RemoteError.wrongPeer }
        let identity = try saved.approver
        let founder = EnrollmentSigningIdentity(identity.publicKey)
        let membership = try EnrollmentMembershipStore(secrets: secrets, binding: binding, pinnedAnchor: binding.anchor)
        _ = try await membership.refresh(from: authority)
        if let registered = try await membership.directoryAgreementKeys().first(where: { $0.endpoint == founder }) {
            guard let key = try saved.directoryAgreementKey,
                  key.publicKey.x963Representation.base64URL == registered.agreementKey else { throw RemoteError.wrongPeer }
            return
        }
        let key = try saved.directoryAgreementKey ?? P256.KeyAgreement.PrivateKey()
        let operation = saved.directoryAgreementOperation ?? UUID()
        saved.directoryAgreementSeed = key.rawRepresentation
        saved.directoryAgreementOperation = operation
        try save(saved)
        _ = try await authority.registerDirectoryKey(binding: binding, role: .client, identity: identity,
                                                     agreement: key, operation: operation)
    }

    func publishRoutingRemovals(
        _ link: CompanionWorkerLink, client: CloudflareRelayClient, executable: URL
    ) async throws {
        guard link.relay == client.relay else { throw RemoteError.wrongPeer }
        let partition = partition(relay: link.relay, accountID: link.accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let account = try link.account
        let authority = enrollmentAuthority(partition: partition, executable: executable)
        let binding = try await authority.savedBinding(pinnedAnchor: account.anchor)
        _ = try await client.synchronizeRoutingRemovals(account: account, key: link.approverRoute,
                                                        binding: binding, authority: authority)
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
        let (link, authority, binding, membership) = try await deploymentContext(
            relay: relay, accountID: accountID, partition: partition, executable: executable
        )
        let credential: ServerEnrollmentCredential
        do {
            credential = try await authority.exportDeploymentCredential(
                signedBy: link.approver, binding: binding, pinnedAnchor: link.account.anchor,
                lifetimeSeconds: lifetimeSeconds, to: destination
            )
        } catch let error as AccountEnrollmentError {
            switch error {
            case .deploymentExportUncertain, .deploymentFileNotConfirmed:
                do {
                    _ = try await membership.refresh(from: authority)
                } catch {
                    // Keep the exact export outcome available for recovery. The settings view refreshes
                    // the list separately and can show the verification error alongside that outcome.
                    logger.error("Could not verify the enrollment checkpoint after an unconfirmed export")
                }
            default: break
            }
            throw error
        }
        do {
            _ = try await membership.refresh(from: authority)
            guard try await membership.credentials().contains(where: { $0.credential == credential }) else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
        } catch {
            throw AccountEnrollmentError.deploymentExportRefreshFailed(credential.id)
        }
        return credential
    }

    func revokeDeploymentCredential(
        _ credentialID: String, relay: RelayEndpoint, accountID: UUID, executable: URL
    ) async throws {
        let partition = partition(relay: relay, accountID: accountID)
        await waitForEnrollmentTurn(partition)
        defer { finishEnrollmentTurn(partition) }
        try Task.checkCancellation()
        let (link, authority, binding, membership) = try await deploymentContext(
            relay: relay, accountID: accountID, partition: partition, executable: executable
        )
        if try await membership.credentials().contains(where: { $0.credential.id == credentialID && $0.revoked }) {
            return
        }
        let signer = try link.approver
        let request = ManageServerEnrollment(account: binding.anchor, actor: EnrollmentSigningIdentity(signer.publicKey),
                                            change: .revokeCredential(credentialID))
        let signed = try SignedAccountEnrollment(request, signer: signer)
        let authorityIdentity = try binding.verifiedAuthority(pinnedAnchor: binding.anchor)
        var confirmedReceipt = false
        do {
            let receipt = try await authority.manage(signed)
            let event = try receipt.verify(EnrollmentMembershipEvent.self, signer: authorityIdentity)
            guard event.account == binding.anchor, event.change == .revokeCredential(credentialID) else {
                throw AccountEnrollmentError.invalidArtifact
            }
            confirmedReceipt = true
            let checkpoint = await membership.checkpoint
            if event.sequence > 0, event.sequence - 1 == checkpoint.sequence {
                try await membership.apply([receipt])
                return
            }
        } catch {
            logger.warning("Could not verify or store the local enrollment revocation receipt")
        }

        do {
            // A cancelled caller can stop waiting for a view update after the helper has
            // committed. Finish verification before letting another account action run.
            try await Task {
                _ = try await membership.refresh(from: authority)
                guard try await membership.credentials().contains(where: {
                    $0.credential.id == credentialID && $0.revoked
                }) else {
                    throw AccountEnrollmentError.invalidCheckpoint
                }
            }.value
        } catch {
            throw confirmedReceipt
                ? AccountEnrollmentError.deploymentRevokeRefreshFailed(credentialID)
                : AccountEnrollmentError.deploymentRevokeUncertain(credentialID)
        }
    }

    private func deploymentContext(
        relay: RelayEndpoint, accountID: UUID, partition: String, executable: URL
    ) async throws -> (CompanionWorkerLink, LocalEnrollmentAuthorityClient, EnrollmentAccountBinding, EnrollmentMembershipStore) {
        guard let link = try load(relay: relay, accountID: accountID), !link.isJoined else {
            throw RemoteError.authenticationRequired
        }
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
