import CryptoKit
import Foundation
import MyTermRemote

/// A request that a machine already on the account has to approve with the code.
struct AccountApprovalRequest: Equatable, Sendable {
    let requestID: String
    let code: String
    let expiresAt: Date
    /// What the approving machine will list it as.
    let name: String
}

/// Makes this Mac part of the signed-in account: its first Mac, or one more client of it.
///
/// Safe to repeat. A Mac that stopped anywhere along the way is recognised by what the relay and
/// the saved link already say.
struct AccountMembership {
    let links: CompanionWorkerLinkStore
    let secrets: any SecretStore
    let client: CloudflareRelayClient
    /// The server binary, which holds the authority of an account created here.
    let authorityExecutable: URL
    let macName: String

    /// The relay takes an approval for this long.
    private static let approvalLifetime: TimeInterval = 300

    /// The name a part of this Mac is approved under, short enough to be shown whole.
    static func name(_ macName: String, part: String) -> String {
        "\(macName.prefix(30)) (\(part))"
    }

    func link(signedIn session: CloudflareRelayClient.Session,
              approval: @Sendable (AccountApprovalRequest) async -> Void) async throws -> CompanionWorkerLink {
        let relay = client.relay
        if let saved = try await links.load(relay: relay, accountID: session.accountId), saved.anchor != nil {
            do {
                _ = try await client.connectTicket(account: saved.account, key: saved.approverRoute)
                if !saved.isJoined { try await finishFounding(saved) }
                return saved
            } catch RemoteError.authenticationRequired {
                // Never established, or removed from the account since. The relay says which below.
            }
        }
        let signingKey = Curve25519.Signing.PrivateKey()
        let agreementKey = P256.KeyAgreement.PrivateKey()
        let rendezvous = try CloudflareApprovalRendezvous(relay: client, applicant: session,
            signingKey: signingKey, agreementKey: agreementKey)
        do {
            try await rendezvous.publishApplicant()
        } catch RemoteError.authenticationRequired {
            // The relay takes a request to join only for an account that exists.
            return try await found(session)
        }
        let name = Self.name(macName, part: "app")
        await approval(AccountApprovalRequest(requestID: rendezvous.rendezvousID, code: rendezvous.approvalCode.digits,
                                              expiresAt: Date().addingTimeInterval(Self.approvalLifetime), name: name))
        let approved: EndpointApprovalBinding
        do {
            approved = try await rendezvous.authenticate()
        } catch RemoteError.wrongPeer {
            throw AccountApprovalNotConfirmed()
        }
        _ = try await rendezvous.completeAsApplicant(secrets: secrets, deviceName: name) { binding, serverEndpointID in
            guard binding.anchor == approved.accountAnchor else { throw RemoteError.wrongPeer }
            let membership = try EnrollmentMembershipStore(secrets: secrets, binding: binding,
                                                           pinnedAnchor: binding.anchor)
            let approver = try await membership.servers().first { try $0.request.server.id == serverEndpointID }
            try await links.saveJoined(relay: relay, accountID: session.accountId, anchor: binding.anchor,
                                       signingKey: signingKey, agreementKey: agreementKey,
                                       approverName: approver?.request.name)
        }
        guard let joined = try await links.load(relay: relay, accountID: session.accountId) else {
            throw RemoteError.invalidResponse
        }
        return joined
    }

    private func found(_ session: CloudflareRelayClient.Session) async throws -> CompanionWorkerLink {
        let link = try await links.prepare(relay: client.relay, accountID: session.accountId,
                                           authorityExecutable: authorityExecutable)
        try Task.checkCancellation()
        let account = try link.account
        let approver = try link.approverRoute
        do {
            // A successful signed action proves this local genesis previously committed.
            _ = try await client.connectTicket(account: account, key: approver)
        } catch RemoteError.authenticationRequired {
            try await client.establish(account: account, key: approver, signedIn: session)
        }
        try await finishFounding(link)
        return link
    }

    private func finishFounding(_ link: CompanionWorkerLink) async throws {
        try await links.recordEstablishedRelayLocation(link, executable: authorityExecutable)
        if try await client.supportsCanonicalRouting() {
            try await links.publishRoutingRemovals(link, client: client, executable: authorityExecutable)
        }
    }
}

/// The two ends did not prove to each other that they hold the same code. The relay's own error for
/// that talks about a paired device, which tells the person nothing they can act on.
struct AccountApprovalNotConfirmed: LocalizedError {
    var errorDescription: String? {
        "The code typed on the other machine did not match. Sign in again for a new code."
    }
}
