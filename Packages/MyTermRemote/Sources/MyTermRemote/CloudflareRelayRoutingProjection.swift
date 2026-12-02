#if os(macOS)
import Foundation

struct EnrollmentRoutingRemovalPage: AccountEnrollmentStatement {
    static let signingPurpose = "relay-routing-removal-page"

    struct Removal: Codable, Sendable {
        let endpointId: String
        let sequence: Int64
    }

    let account: String
    let after: EnrollmentMembershipCheckpoint
    let locationDigest: String
    let locationSequence: Int64
    let removals: [Removal]
    let through: EnrollmentMembershipCheckpoint
}

extension CloudflareRelayClient {
    private static let routingCatchUpPageLimit = 8

    /// Replay public removal receipts from the relay's durable checkpoint. An interrupted call
    /// resumes from the checkpoint the relay confirms on the next call.
    public func synchronizeRoutingRemovals(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
        binding: EnrollmentAccountBinding, authority: LocalEnrollmentAuthorityClient
    ) async throws -> EnrollmentMembershipCheckpoint {
        try await synchronizeRoutingRemovals(account: account, binding: binding, authority: authority) { request in
            let signed = RoutingRemovalsSubmission(endpointId: key.endpointID, genesis: request.genesis,
                location: request.location, page: request.page)
            return try await act(.canonicalRouteRemovals, account: account, key: key, body: JSONEncoder().encode(signed))
        }
    }

    func synchronizeMovedRoutingRemovals(
        account: CloudflareRelayAccount, signedIn session: Session, binding: EnrollmentAccountBinding,
        authority: LocalEnrollmentAuthorityClient
    ) async throws -> EnrollmentMembershipCheckpoint {
        guard account.id == session.accountId else { throw RemoteError.wrongPeer }
        return try await synchronizeRoutingRemovals(account: account, binding: binding, authority: authority) { request in
            try await movePost("move-stage/routing", session: session, input: request)
        }
    }

    private func synchronizeRoutingRemovals(
        account: CloudflareRelayAccount, binding: EnrollmentAccountBinding, authority: LocalEnrollmentAuthorityClient,
        submit: (RoutingRemovalsSubmission) async throws -> RoutingRemovalsResponse
    ) async throws -> EnrollmentMembershipCheckpoint {
        let authorityKey = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        guard let location = try await authority.relayLocation(binding: binding, pinnedAnchor: account.anchor) else {
            throw AccountEnrollmentError.wrongAccount
        }
        let selected = try location.verify(EnrollmentRelayLocation.self, signer: authorityKey)
        guard selected.account == account.anchor, selected.relayOrigin == relay.canonicalOrigin,
              selected.relayAccountId == account.id.uuidString.lowercased(),
              (0...9_007_199_254_740_991).contains(selected.sequence),
              CloudflareRelayFrame.isDigest(selected.previous),
              (selected.sequence == 0) == (selected.previous == account.anchor) else {
            throw AccountEnrollmentError.wrongAccount
        }
        let locationDigest = try location.digest(EnrollmentRelayLocation.self)
        func checkpointFor(_ page: SignedAccountEnrollment? = nil) async throws -> EnrollmentMembershipCheckpoint {
            let request = RoutingRemovalsSubmission(endpointId: nil, genesis: binding.genesis, location: location, page: page)
            let response = try await submit(request)
            guard Self.validRoutingCheckpoint(response.checkpoint, anchor: account.anchor) else { throw RemoteError.invalidResponse }
            return response.checkpoint
        }
        var checkpoint = try await checkpointFor()
        for index in 0...Self.routingCatchUpPageLimit {
            try Task.checkCancellation()
            let signed = try await authority.routingRemovals(after: checkpoint)
            try Task.checkCancellation()
            let page = try signed.verify(EnrollmentRoutingRemovalPage.self, signer: authorityKey)
            guard page.account == account.anchor, page.locationDigest == locationDigest,
                  page.locationSequence == selected.sequence, page.after == checkpoint,
                  Self.validRoutingCheckpoint(page.through, anchor: account.anchor),
                  (0...64).contains(page.through.sequence - checkpoint.sequence) else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            if page.through == checkpoint && page.removals.isEmpty { return checkpoint }
            guard page.through.sequence > checkpoint.sequence, page.through.digest != checkpoint.digest else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            if index == Self.routingCatchUpPageLimit { break }
            do {
                let acknowledged = try await checkpointFor(signed)
                guard acknowledged == page.through else { throw RemoteError.invalidResponse }
                checkpoint = acknowledged
            } catch RemoteError.server(status: 409) {
                let current = try await checkpointFor()
                guard current.sequence > checkpoint.sequence else { throw AccountEnrollmentError.invalidCheckpoint }
                checkpoint = current
            }
        }
        throw AccountEnrollmentError.membershipCatchUpRequired
    }

    private static func validRoutingCheckpoint(_ value: EnrollmentMembershipCheckpoint, anchor: String) -> Bool {
        (0...9_007_199_254_740_991).contains(value.sequence) && CloudflareRelayFrame.isDigest(value.digest) &&
            (value.sequence == 0) == (value.digest == anchor)
    }

    private struct RoutingRemovalsSubmission: Encodable, Sendable {
        let endpointId: String?
        let genesis: SignedAccountEnrollment
        let location: SignedAccountEnrollment
        let page: SignedAccountEnrollment?
    }

    private struct RoutingRemovalsResponse: Decodable, Sendable {
        let checkpoint: EnrollmentMembershipCheckpoint
    }
}
#endif
