import Foundation

public struct EnrollmentMembershipCheckpoint: Codable, Equatable, Sendable {
    public let sequence: Int64
    public let digest: String
}

public enum ServerEnrollmentMembership: String, Codable, Equatable, Sendable {
    case provisional
    case canonical
    case freshApprovalRequired
}

public struct EnrolledServer: Codable, Equatable, Sendable {
    public let request: ServerEnrollmentRequest
    public let membership: ServerEnrollmentMembership
    let enrollmentDigest: String
}

public struct EnrollmentCredentialSummary: Equatable, Sendable {
    public let credential: ServerEnrollmentCredential
    public let expiration: EnrollmentCredentialStatus
    public let revoked: Bool
}

public actor EnrollmentMembershipStore {
    private static let persistenceLock = NSLock()
    private static let pageSize = 128
    private static let catchUpPageLimit = 8

    private struct DirectoryCheckpoint: Codable, Equatable {
        let epoch: Int64
        let digest: String
    }

    private struct State: Codable {
        var checkpoint: EnrollmentMembershipCheckpoint
        var credentials: [String: ServerEnrollmentCredential] = [:]
        var revoked: Set<String> = []
        var removed: Set<String> = []
        var servers: [String: EnrolledServer] = [:]
        var clients: [String: EnrollmentSigningIdentity]?
        var directoryKeys: [String: DirectoryAgreementRegistration]?
        var retiredDirectoryKeys: Set<String>?
        var directoryCheckpoint: DirectoryCheckpoint?
        var observedTime: Int64 = 0
    }

    private let secrets: any SecretStore
    private let storageAccount: String
    private let binding: EnrollmentAccountBinding
    private let authority: EnrollmentSigningIdentity
    private let firstClient: EnrollmentSigningIdentity
    private var clockReference = ContinuousClock.now
    private var clockFloor: Int64
    private var state: State
    private var snapshot: Data?

    public init(secrets: any SecretStore, binding: EnrollmentAccountBinding, pinnedAnchor: String) throws {
        self.secrets = secrets
        self.binding = binding
        authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        firstClient = try binding.genesis.read(EnrollmentAccountGenesis.self).firstClient
        storageAccount = "enrollment-membership-v1-\(pinnedAnchor)"
        snapshot = try secrets.read(account: storageAccount)
        if let saved = snapshot {
            state = try JSONDecoder().decode(State.self, from: saved)
        } else {
            state = State(checkpoint: EnrollmentMembershipCheckpoint(sequence: 0, digest: pinnedAnchor))
        }
        clockFloor = max(state.observedTime, Int64(Date().timeIntervalSince1970))
    }

    public var checkpoint: EnrollmentMembershipCheckpoint { state.checkpoint }

    public func servers() throws -> [EnrolledServer] {
        try requireCurrentSnapshot()
        return state.servers.sorted { $0.key < $1.key }.map(\.value)
    }

    public func approvedClients() throws -> [EnrollmentSigningIdentity] {
        try requireCurrentSnapshot()
        var clients = state.clients ?? [:]
        let founderID = try firstClient.id
        if !state.removed.contains(founderID) { clients[founderID] = firstClient }
        return clients.sorted { $0.key < $1.key }.map(\.value)
    }

    public func directoryAgreementKeys() throws -> [DirectoryAgreementRegistration] {
        try requireCurrentSnapshot()
        return (state.directoryKeys ?? [:]).sorted { $0.key < $1.key }.map(\.value)
    }

    func directoryEncryptionState() throws -> (account: String, checkpoint: EnrollmentMembershipCheckpoint,
                                                keys: [String: DirectoryAgreementRegistration]) {
        try requireCurrentSnapshot()
        var active = Set(try approvedClients().map { try $0.id })
        active.formUnion(state.servers.compactMap { id, server in server.membership == .canonical ? id : nil })
        let keys = state.directoryKeys ?? [:]
        guard !active.isEmpty, Set(keys.keys) == active else { throw AccountEnrollmentError.invalidCheckpoint }
        return (binding.anchor, state.checkpoint, keys)
    }

    func rememberDirectoryEpoch(_ receipt: DirectoryEpochReceipt, signed: SignedAccountEnrollment) throws {
        try requireCurrentSnapshot()
        let proposal = receipt.proposal
        guard proposal.account == binding.anchor, proposal.membershipSequence == state.checkpoint.sequence,
              proposal.membershipHead == state.checkpoint.digest else { throw AccountEnrollmentError.invalidCheckpoint }
        let verified = DirectoryCheckpoint(epoch: receipt.epoch, digest: try signed.digest(DirectoryEpochReceipt.self))
        if let previous = state.directoryCheckpoint {
            if previous == verified { return }
            guard verified.epoch > previous.epoch else { throw AccountEnrollmentError.invalidCheckpoint }
        }
        var next = state
        next.directoryCheckpoint = verified
        try persist(next)
    }

    public func credentials() throws -> [EnrollmentCredentialSummary] {
        try requireCurrentSnapshot()
        let now = try currentTime()
        let summaries = state.credentials.sorted { $0.key < $1.key }.map { id, credential in
            EnrollmentCredentialSummary(credential: credential, expiration: credential.status(at: now),
                                        revoked: state.revoked.contains(id))
        }
        // Keep a reported warning from moving backwards after a clock change or restart.
        if summaries.contains(where: { $0.expiration != $0.credential.status(at: state.observedTime) }) {
            var next = state
            next.observedTime = now
            try persist(next)
        }
        return summaries
    }

    #if os(macOS)
    /// Verifies the local authority through its current head. A catch-up retry resumes from persisted progress.
    public func refresh(from authority: LocalEnrollmentAuthorityClient) async throws -> EnrollmentMembershipCheckpoint {
        for index in 0...Self.catchUpPageLimit {
            try Task.checkCancellation()
            try requireCurrentSnapshot()
            let previous = state.checkpoint
            let page = try await authority.events(after: previous, pinnedAnchor: binding.anchor)
            try Task.checkCancellation()
            guard state.checkpoint == previous else { continue }
            if index == Self.catchUpPageLimit, !page.isEmpty { break }
            try apply(page)
            if page.count < Self.pageSize { return state.checkpoint }
        }
        throw AccountEnrollmentError.membershipCatchUpRequired
    }
    #endif

    public func apply(_ page: [SignedAccountEnrollment]) throws {
        try requireCurrentSnapshot()
        guard page.count <= Self.pageSize else { throw AccountEnrollmentError.invalidCheckpoint }
        var next = state
        for signed in page {
            let event = try signed.verify(EnrollmentMembershipEvent.self, signer: authority)
            let digest = try signed.digest(EnrollmentMembershipEvent.self)
            guard event.account == binding.anchor else { throw AccountEnrollmentError.wrongAccount }
            if event.sequence == next.checkpoint.sequence, digest == next.checkpoint.digest { continue }
            guard next.checkpoint.sequence < Int64.max, event.sequence == next.checkpoint.sequence + 1,
                  event.previous == next.checkpoint.digest else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            try apply(event.change, into: &next)
            next.checkpoint = EnrollmentMembershipCheckpoint(sequence: event.sequence, digest: digest)
        }
        if next.checkpoint != state.checkpoint { try persist(next) }
    }

    public func observe(_ presentation: ServerEnrollmentPresentation) throws -> EnrolledServer {
        try observe(presentation, at: currentTime())
    }

    private func currentTime() throws -> Int64 {
        let instant = ContinuousClock.now
        let elapsed = clockReference.duration(to: instant).components.seconds
        let (projected, overflow) = clockFloor.addingReportingOverflow(elapsed)
        guard !overflow else { throw AccountEnrollmentError.invalidArtifact }
        let observedTime = max(state.observedTime, Int64(Date().timeIntervalSince1970))
        if observedTime > projected {
            clockFloor = observedTime
            clockReference = instant
        }
        return max(projected, observedTime)
    }

    func observe(_ presentation: ServerEnrollmentPresentation, at now: Int64) throws -> EnrolledServer {
        try requireCurrentSnapshot()
        let verified = try presentation.verified(binding: binding, pinnedAnchor: binding.anchor)
        let request = verified.request
        let credential = verified.credential
        let serverID = try request.server.id
        let digest = try presentation.request.digest(ServerEnrollmentRequest.self)
        var next = state
        try checkServerRole(request.server, credential: credential, in: next)
        if now > next.observedTime { next.observedTime = now }
        if let prior = next.servers[serverID] {
            guard prior.enrollmentDigest == digest else { throw AccountEnrollmentError.identityConflict }
            if next.observedTime != state.observedTime { try persist(next) }
            return prior
        }
        if let issued = next.credentials[credential.id], issued != credential {
            throw AccountEnrollmentError.invalidArtifact
        }
        guard credential.mode == .reusable, !next.revoked.contains(credential.id),
              next.observedTime >= credential.issuedAt, next.observedTime < credential.expiresAt else {
            if next.observedTime != state.observedTime { try persist(next) }
            throw AccountEnrollmentError.freshApprovalRequired
        }
        let server = EnrolledServer(request: request, membership: .provisional, enrollmentDigest: digest)
        next.servers[serverID] = server
        try persist(next)
        return server
    }

    private func checkServerRole(
        _ server: EnrollmentSigningIdentity, credential: ServerEnrollmentCredential, in next: State
    ) throws {
        let id = try server.id
        if next.removed.contains(id) { throw AccountEnrollmentError.identityRemoved }
        guard server != authority, server != firstClient, server != credential.holder,
              next.clients?[id] == nil,
              !next.credentials.values.contains(where: { $0.holder == server }) else {
            throw AccountEnrollmentError.identityConflict
        }
    }

    private func apply(_ change: EnrollmentMembershipChange, into next: inout State) throws {
        switch change {
        case .issue(let credential):
            try credential.validate()
            guard credential.account == binding.anchor, next.credentials[credential.id] == nil,
                  try next.clients?[credential.holder.id] == nil else {
                throw AccountEnrollmentError.invalidArtifact
            }
            next.credentials[credential.id] = credential
        case .revokeCredential(let id):
            guard next.credentials[id] != nil else { throw AccountEnrollmentError.invalidArtifact }
            next.revoked.insert(id)
            for (serverID, server) in next.servers where server.request.credential == id && server.membership == .provisional {
                next.servers[serverID] = EnrolledServer(request: server.request, membership: .freshApprovalRequired,
                                                       enrollmentDigest: server.enrollmentDigest)
            }
        case .removeIdentity(let identity):
            let id = try identity.id
            next.removed.insert(id)
            next.servers.removeValue(forKey: id)
            next.clients?.removeValue(forKey: id)
            if let prior = next.directoryKeys?.removeValue(forKey: id) {
                if next.retiredDirectoryKeys == nil { next.retiredDirectoryKeys = [] }
                next.retiredDirectoryKeys?.insert(prior.agreementKey)
            }
        case .admit(let admission):
            let request = admission.request
            let id = try request.server.id
            try request.validate()
            guard request.account == binding.anchor, let credential = next.credentials[request.credential],
                  try SignedAccountEnrollment.digest(of: request) == admission.enrollmentDigest else {
                throw AccountEnrollmentError.invalidArtifact
            }
            try checkServerRole(request.server, credential: credential, in: next)
            if let confirmer = admission.confirmedBy {
                guard try isApprovedActor(confirmer, in: next) else {
                    throw AccountEnrollmentError.invalidArtifact
                }
            } else if next.revoked.contains(request.credential) {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            if let prior = next.servers[id], prior.membership == .canonical,
               prior.enrollmentDigest != admission.enrollmentDigest {
                throw AccountEnrollmentError.identityConflict
            }
            next.servers[id] = EnrolledServer(request: request, membership: .canonical,
                                              enrollmentDigest: admission.enrollmentDigest)
        case .admitClient(let admission):
            let id = try admission.client.id
            let proof = try admission.proof.verify(ClientApprovalProof.self, signer: admission.client)
            guard try isApprovedActor(admission.approvedBy, in: next),
                  proof.account == binding.anchor, proof.applicant == admission.client, proof.approver == admission.approvedBy,
                  CloudflareRelayFrame.isDigest(proof.transcriptDigest),
                  admission.client != firstClient, admission.client != authority,
                  !next.removed.contains(id), next.clients?[id] == nil,
                  next.servers[id] == nil,
                  !next.credentials.values.contains(where: { $0.holder == admission.client }) else {
                throw AccountEnrollmentError.invalidArtifact
            }
            if next.clients == nil { next.clients = [:] }
            next.clients?[id] = admission.client
        case .registerDirectoryKey(let registration):
            let id = try registration.endpoint.id
            guard try isApprovedActor(registration.endpoint, in: next),
                  !(next.retiredDirectoryKeys ?? []).contains(registration.agreementKey),
                  !(next.directoryKeys ?? [:]).contains(where: { $0.key != id && $0.value.agreementKey == registration.agreementKey }) else {
                throw AccountEnrollmentError.invalidArtifact
            }
            _ = try registration.agreementPublicKey
            if let prior = next.directoryKeys?[id], prior.agreementKey != registration.agreementKey {
                if next.retiredDirectoryKeys == nil { next.retiredDirectoryKeys = [] }
                next.retiredDirectoryKeys?.insert(prior.agreementKey)
            }
            if next.directoryKeys == nil { next.directoryKeys = [:] }
            next.directoryKeys?[id] = registration
        case .approveClient, .freshApprove, .proveDirectoryKey:
            throw AccountEnrollmentError.invalidArtifact
        }
    }

    private func isApprovedActor(_ identity: EnrollmentSigningIdentity, in state: State) throws -> Bool {
        let id = try identity.id
        return !state.removed.contains(id) && (identity == firstClient || state.clients?[id] != nil ||
            state.servers[id]?.membership == .canonical)
    }

    private func requireCurrentSnapshot() throws {
        guard try secrets.read(account: storageAccount) == snapshot else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
    }

    private func persist(_ next: State) throws {
        let encoded = try JSONEncoder().encode(next)
        let expected = snapshot
        let secrets = self.secrets
        let account = storageAccount
        try Self.persistenceLock.withLock {
            guard try secrets.read(account: account) == expected else {
                throw AccountEnrollmentError.invalidCheckpoint
            }
            try secrets.write(encoded, account: account)
        }
        snapshot = encoded
        state = next
    }
}
