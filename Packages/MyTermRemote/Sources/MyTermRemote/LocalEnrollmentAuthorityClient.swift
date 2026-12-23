#if os(macOS)
import CryptoKit
import Darwin
import Foundation

public actor LocalEnrollmentAuthorityClient {
    private enum Operation: String {
        case authorityIdentity = "authority-identity"
        case accountBinding = "account-binding"
        case configureAuthority = "configure-authority"
        case authorityRequest = "authority-request"
        case issueMoveInstallation = "issue-move-installation"
        case relayRoutingRequest = "relay-routing-request"
        case relayMembership = "relay-membership-sync"
        case relayMembershipCheckpoint = "relay-membership-checkpoint"
        case relayLocation = "relay-location"
        case provisioningStatus = "provisioning-status"
        case relayAccess = "relay-access"

        var inputLimit: Int {
            switch self {
            case .issueMoveInstallation: 32 * 1_024 * 1_024
            case .relayMembership: 1_024 * 1_024
            default: 96 * 1_024
            }
        }
    }

    private struct AuthorityRequest: Encodable {
        let operation: String
        var request: SignedAccountEnrollment?
        var presentation: ServerEnrollmentPresentation?
        var after: Int64?
        var scope: MembershipEventScope?
        var commit: SignedAccountEnrollment?
    }

    private struct DeploymentExport: Encodable {
        let operation = "export-deployment"
        let request: SignedAccountEnrollment
        let pinnedAnchor: String
        let holderSeed: String
        let destination: String
    }

    private struct DeploymentExportResult: Decodable {
        enum Status: String, Decodable {
            case destinationExists = "destination-exists"
            case destinationUnavailable = "destination-unavailable"
            case issued
        }

        let status: Status
        let certificate: SignedAccountEnrollment?
        let fileConfirmed: Bool?
    }

    private struct SingleUseEnrollmentFile: Encodable {
        let version = 1
        let attempt: String
        let binding: EnrollmentAccountBinding
        let credential: SignedAccountEnrollment
    }

    public struct IssuedSingleUseEnrollment: Sendable, Equatable {
        public let credential: ServerEnrollmentCredential
        public let file: Data
    }

    private struct MembershipEventScope: Encodable {
        let account: String
        let digest: String
    }

    private struct NativeMoveExportRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-native-export"
        let account: String
        let actor: EnrollmentSigningIdentity
        let fenceDigest: String
        let requestId: String
        let sourceSigningKey: EnrollmentSigningIdentity
        let ticketDigest: String
    }

    private struct NativeMoveExport: Encodable {
        let operation = "export-native-move-sections"
        let input: Input

        struct Input: Encodable {
            let ticket: SignedAccountEnrollment
            let destination: MoveDestination
            let sourceFence: SignedAccountEnrollment
            let request: SignedAccountEnrollment
        }
    }

    struct MoveDestination: Encodable, Sendable {
        let origin: String
        let relayAccountId: String
        let signingKey: EnrollmentSigningIdentity
        let requestId: String
        let requiredFeatures: [String]
    }

    private struct MoveAuthorizationInput: Encodable {
        let operation = "authorize-relay-move-source"
        let ticket: SignedAccountEnrollment
        let destination: MoveDestination
        let issuer: EnrollmentSigningIdentity
        let grant: SignedAccountEnrollment
    }

    private struct MoveAbortRequest: AccountEnrollmentStatement {
        static let signingPurpose = "abort-relay-move"
        let account: String
        let actor: EnrollmentSigningIdentity
        let requestId: String
        let ticketDigest: String
    }

    private struct MoveAbortReceipt: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-source-abort"
        let account: String
        let previous: String
        let requestId: String
        let sourceAccountId: String
        let sourceOrigin: String
        let ticketDigest: String
    }

    private struct MoveFinalApproval: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-final-approval"
        let account: String
        let actor: EnrollmentSigningIdentity
        let fenceDigest: String
        let manifestDigest: String
        let preparedDigest: String
        let previous: String
        let requestId: String
        let sourceSigningKey: EnrollmentSigningIdentity
        let ticketDigest: String
    }

    private struct MoveCommitInput: Encodable {
        let operation = "commit-relay-move"
        let input: Input

        struct Input: Encodable {
            let ticket: SignedAccountEnrollment
            let destination: MoveDestination
            let sourceFence: SignedAccountEnrollment
            let prepared: SignedAccountEnrollment
            let approval: SignedAccountEnrollment
        }
    }

    public struct NativeMoveSections: Decodable, Sendable {
        public let enrollmentAllocations: String
        public let membership: String
        public let relayConfiguration: String
    }

    private struct MoveInstallation: AccountEnrollmentStatement, Equatable {
        static let signingPurpose = "relay-move-installation"
        let account: String
        let challenge: String
        let commitDigest: String
        let destinationAccountId: String
        let destinationOrigin: String
        let expiresAt: Int64
        let membershipHead: String
        let membershipSequence: Int64
        let sections: [AccountRelayMoveSealer.Transfer.SectionDigest]
    }

    private struct MoveInstallationRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-installation-request"
        let actor: EnrollmentSigningIdentity
        let proof: MoveInstallation
    }

    private struct MoveInstallationInput: Encodable {
        let commit: SignedAccountEnrollment
        let directorySection: String
        let request: SignedAccountEnrollment
        let ticket: SignedAccountEnrollment
    }

    private struct RecoveryInstallationCommand: Encodable {
        struct Input: Encodable {
            let commit: SignedAccountEnrollment
            let manifest: AccountRelayRecoveryManifest
            let request: SignedAccountEnrollment
        }

        let operation = "issue-recovery-move-installation"
        let input: Input
    }

    private struct MoveActivationRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-activation-request"
        let actor: EnrollmentSigningIdentity
        let proof: AccountRelayMoveActivation
    }

    private struct RecoveryMoveActivationRequest: AccountEnrollmentStatement {
        static let signingPurpose = "relay-move-recovery-activation-request"
        let actor: EnrollmentSigningIdentity
        let proof: AccountRelayRecoveryActivation
    }

    private struct RoutingRemovalsRequest: Encodable {
        let operation = "relay-routing-removals"
        let after: EnrollmentMembershipCheckpoint
    }

    private let executable: URL
    private let stateDirectory: URL
    private let processTimeout: Duration

    public init(executable: URL, stateDirectory: URL) {
        self.init(executable: executable, stateDirectory: stateDirectory, processTimeout: .seconds(15))
    }

    init(executable: URL, stateDirectory: URL, processTimeout: Duration) {
        self.executable = executable
        self.stateDirectory = stateDirectory
        self.processTimeout = processTimeout
    }

    public func bootstrap(firstClient: Curve25519.Signing.PrivateKey) throws -> EnrollmentAccountBinding {
        let client = EnrollmentSigningIdentity(firstClient.publicKey)
        let saved: EnrollmentAccountBinding? = try run(.accountBinding)
        let binding: EnrollmentAccountBinding
        if let saved {
            _ = try saved.verifiedAuthority(pinnedAnchor: saved.anchor)
            let genesis = try saved.genesis.read(EnrollmentAccountGenesis.self)
            guard genesis.firstClient == client else { throw AccountEnrollmentError.wrongAccount }
            binding = saved
        } else {
            let authority: EnrollmentSigningIdentity = try run(.authorityIdentity)
            let genesis = EnrollmentAccountGenesis(firstClient: client, authority: authority)
            binding = try EnrollmentAccountGenesis.binding(from: SignedAccountEnrollment(genesis, signer: firstClient))
        }
        let configured: String = try run(.configureAuthority, input: binding)
        guard configured == binding.anchor else { throw AccountEnrollmentError.wrongAccount }
        return binding
    }

    public func savedBinding(pinnedAnchor: String) throws -> EnrollmentAccountBinding {
        let saved: EnrollmentAccountBinding? = try run(.accountBinding)
        guard let saved else { throw AccountEnrollmentError.localAuthorityFailed }
        _ = try saved.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        return saved
    }

    public func exportDeploymentCredential(
        signedBy approver: Curve25519.Signing.PrivateKey, binding: EnrollmentAccountBinding,
        pinnedAnchor: String, lifetimeSeconds: Int64? = nil, to destination: URL
    ) throws -> ServerEnrollmentCredential {
        _ = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        guard destination.isFileURL, destination.path.hasPrefix("/") else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let holder = Curve25519.Signing.PrivateKey()
        let request = IssueEnrollmentCredential(
            account: pinnedAnchor, creator: EnrollmentSigningIdentity(approver.publicKey),
            holder: EnrollmentSigningIdentity(holder.publicKey), mode: .reusable, lifetimeSeconds: lifetimeSeconds
        )
        let signed = try SignedAccountEnrollment(request, signer: approver)
        let id = try signed.digest(IssueEnrollmentCredential.self)
        let result: DeploymentExportResult = try run(.authorityRequest, input: DeploymentExport(
            request: signed, pinnedAnchor: pinnedAnchor, holderSeed: holder.rawRepresentation.enrollmentBase64,
            destination: destination.path
        ), uncertainExportID: id)
        switch result.status {
        case .destinationExists: throw AccountEnrollmentError.deploymentDestinationExists
        case .destinationUnavailable: throw AccountEnrollmentError.deploymentDestinationUnavailable
        case .issued: break
        }
        guard let certificate = result.certificate, let fileConfirmed = result.fileConfirmed,
              let issued = try? ServerEnrollmentCredential.verified(certificate, binding: binding, pinnedAnchor: pinnedAnchor),
              issued.mode == request.mode, issued.holder == request.holder, issued.creator == request.creator,
              issued.id == id else {
            throw AccountEnrollmentError.deploymentExportUncertain(id)
        }
        guard fileConfirmed else { throw AccountEnrollmentError.deploymentFileNotConfirmed(id) }
        return issued
    }

    public func issueSingleUseEnrollmentFile(
        for holder: EnrollmentSigningIdentity, attempt: UUID, signedBy approver: Curve25519.Signing.PrivateKey,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, lifetimeSeconds: Int64? = nil
    ) throws -> IssuedSingleUseEnrollment {
        let lifetime = lifetimeSeconds ?? ServerEnrollmentCredential.maximumSingleUseLifetime
        guard (1...ServerEnrollmentCredential.maximumSingleUseLifetime).contains(lifetime) else {
            throw AccountEnrollmentError.singleUseCredentialInvalidLifetime
        }
        _ = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let request = IssueEnrollmentCredential(
            account: pinnedAnchor, operation: attempt, creator: EnrollmentSigningIdentity(approver.publicKey),
            holder: holder, mode: .singleUse, lifetimeSeconds: lifetimeSeconds
        )
        let signed = try SignedAccountEnrollment(request, signer: approver)
        let receipt = try issue(signed)
        let credential = try ServerEnrollmentCredential.verified(receipt, binding: binding, pinnedAnchor: pinnedAnchor)
        guard credential.mode == request.mode, credential.holder == request.holder, credential.creator == request.creator,
              credential.expiresAt - credential.issuedAt == lifetime,
              try credential.id == signed.digest(IssueEnrollmentCredential.self) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let now = Int64(Date().timeIntervalSince1970)
        guard now >= credential.issuedAt else { throw AccountEnrollmentError.singleUseCredentialNotYetValid(credential.id) }
        guard now < credential.expiresAt else { throw AccountEnrollmentError.singleUseCredentialExpired(credential.id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let file = try encoder.encode(SingleUseEnrollmentFile(attempt: request.operation, binding: binding, credential: receipt))
        return IssuedSingleUseEnrollment(credential: credential, file: file)
    }

    public func issue(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "issue", request: request))
    }

    public func redeem(_ presentation: ServerEnrollmentPresentation) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "redeem", presentation: presentation))
    }

    public func manage(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "manage", request: request))
    }

    public func authorizeRelayRouting(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "authorize-relay-routing", request: request))
    }

    /// Install the current signed client pins in a provisioned server on this Mac.
    func synchronizeRelayMembership(on serverDirectory: URL, binding: EnrollmentAccountBinding,
                                    checkpoint: EnrollmentMembershipCheckpoint, serverEndpointID: String) async throws {
        struct Page: Encodable {
            let authorization: SignedAccountEnrollment
            let events: [SignedAccountEnrollment]
        }
        let server = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: serverDirectory)
        let authorization = try await relayMembershipAuthorization(for: server)
        let authority = try binding.verifiedAuthority(pinnedAnchor: binding.anchor)
        let accepted = try authorization.verify(EnrollmentRoutingAuthorization.self, signer: authority)
        guard try accepted.request.endpoint.id == serverEndpointID,
              accepted.membershipSequence == checkpoint.sequence, accepted.membershipHead == checkpoint.digest else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        var installed: EnrollmentMembershipCheckpoint = try await server.run(.relayMembershipCheckpoint)
        var history: [SignedAccountEnrollment] = []
        while installed != checkpoint {
            try Task.checkCancellation()
            guard installed.sequence < checkpoint.sequence, history.count < 512 else {
                throw AccountEnrollmentError.membershipCatchUpRequired
            }
            let pending = try events(after: installed, pinnedAnchor: binding.anchor)
            guard !pending.isEmpty else { throw AccountEnrollmentError.invalidCheckpoint }
            for signed in pending.prefix(min(512 - history.count, Int(checkpoint.sequence - installed.sequence))) {
                let event = try signed.verify(EnrollmentMembershipEvent.self, signer: authority)
                guard event.sequence == installed.sequence + 1, event.previous == installed.digest,
                      event.account == binding.anchor else { throw AccountEnrollmentError.invalidCheckpoint }
                history.append(signed)
                installed = try EnrollmentMembershipCheckpoint(sequence: event.sequence,
                    digest: signed.digest(EnrollmentMembershipEvent.self))
            }
        }
        try Task.checkCancellation()
        let applied: EnrollmentMembershipCheckpoint = try await server.run(.relayMembership,
            input: Page(authorization: authorization, events: history))
        guard applied == checkpoint else { throw AccountEnrollmentError.invalidCheckpoint }
    }

    func prepareLocalRelayPeer(at directory: URL, binding: EnrollmentAccountBinding,
                               location: SignedAccountEnrollment) async throws -> String {
        struct Provisioning: Decodable { let presentation: ServerEnrollmentPresentation }
        let server = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: directory)
        let status: Provisioning = try await server.run(.provisioningStatus)
        let enrolled = try ServerEnrollmentRequest.verified(status.presentation.request, pinnedAnchor: binding.anchor)
        guard enrolled.relayAccess else { throw RemoteError.wrongPeer }
        let _: EnrollmentRelayLocation = try await server.run(.relayLocation, input: location)
        let authorization = try await relayMembershipAuthorization(for: server)
        let signer = try binding.verifiedAuthority(pinnedAnchor: binding.anchor)
        let accepted = try authorization.verify(EnrollmentRoutingAuthorization.self, signer: signer)
        guard accepted.role == "server", accepted.request.endpoint == enrolled.server else { throw RemoteError.wrongPeer }
        return try accepted.request.endpoint.id
    }

    private func relayMembershipAuthorization(for server: LocalEnrollmentAuthorityClient) async throws
        -> SignedAccountEnrollment {
        struct Nonce: Encodable { let challenge: String }
        let challenge = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64URL }
        let request: SignedAccountEnrollment = try await server.run(.relayRoutingRequest, input: Nonce(challenge: challenge))
        return try authorizeRelayRouting(request)
    }

    public func requireReadyLocalRelayServer(at directory: URL, pinnedAnchor: String) async throws {
        struct Access: Decodable {
            let account: String
            let enabled: Bool
            let pendingDelivery: Bool
        }
        let server = LocalEnrollmentAuthorityClient(executable: executable, stateDirectory: directory)
        let access: Access = try await server.run(.relayAccess, input: ["operation": "status"])
        guard access.account == pinnedAnchor else { throw AccountEnrollmentError.wrongAccount }
        guard access.enabled, !access.pendingDelivery else { throw AccountEnrollmentError.serverRelayNotReady }
        // An authenticated settings delivery requires an installed location and a canonical route.
        _ = try await relayMembershipAuthorization(for: server)
    }

    public func issueDirectoryEpoch(_ proposal: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "issue-directory-epoch", request: proposal))
    }

    public func registerDirectoryKey(binding: EnrollmentAccountBinding, role: DirectoryKeyRole,
                                     identity: Curve25519.Signing.PrivateKey, agreement: P256.KeyAgreement.PrivateKey,
                                     operation: UUID = UUID()) throws
        -> SignedAccountEnrollment {
        let request = try DirectoryKeyPossessionRequest(account: binding.anchor, identity: identity, agreement: agreement,
                                                         operation: operation)
        let challenge = try beginDirectoryKeyPossession(request.proposal)
        let response = try request.response(to: challenge, accountBinding: binding, role: role, identity: identity, agreement: agreement)
        return try manage(response)
    }

    func beginDirectoryKeyPossession(_ request: SignedAccountEnrollment) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: AuthorityRequest(operation: "begin-directory-key-possession", request: request))
    }

    public func directoryEpoch() throws -> SignedAccountEnrollment? {
        try run(.authorityRequest, input: AuthorityRequest(operation: "directory-epoch"))
    }

    public func exportNativeMoveSections(
        ticket: SignedAccountEnrollment, destination: CloudflareRelayClient.MoveSigningIdentity, destinationAccountID: UUID,
        sourceFence: SignedAccountEnrollment, source: CloudflareRelayClient.MoveSigningIdentity, pinnedAnchor: String,
        requestID: String, requiredFeatures: [String], signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> NativeMoveSections {
        let selected = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let fence = try sourceFence.verify(AccountRelayMoveSourceFence.self, signer: source.signingKey)
        let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
        let target = destinationAccountID.uuidString.lowercased()
        guard selected.account == pinnedAnchor, fence.account == pinnedAnchor,
              selected.destinationAccountId == target, selected.destinationOrigin == destination.origin,
              selected.sourceOrigin == source.origin, fence.sourceOrigin == source.origin,
              selected.requestId == requestID, fence.requestId == requestID,
              fence.ticketDigest == ticketDigest, selected.requiredFeatures == requiredFeatures else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let proof = try SignedAccountEnrollment(NativeMoveExportRequest(account: pinnedAnchor,
            actor: EnrollmentSigningIdentity(actor.publicKey), fenceDigest: sourceFence.digest(AccountRelayMoveSourceFence.self),
            requestId: requestID, sourceSigningKey: source.signingKey, ticketDigest: ticketDigest), signer: actor)
        let pin = MoveDestination(origin: destination.origin, relayAccountId: target, signingKey: destination.signingKey,
            requestId: requestID, requiredFeatures: requiredFeatures)
        return try run(.authorityRequest, input: NativeMoveExport(input: .init(ticket: ticket, destination: pin,
            sourceFence: sourceFence, request: proof)))
    }

    public func authorizeMoveSource(
        ticket: SignedAccountEnrollment, destination: CloudflareRelayClient.MoveSigningIdentity, destinationAccountID: UUID,
        requestID: String, requiredFeatures: [String], grant: SignedAccountEnrollment, issuer: EnrollmentSigningIdentity,
        binding: EnrollmentAccountBinding, pinnedAnchor: String
    ) throws -> SignedAccountEnrollment {
        _ = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let selected = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let target = destinationAccountID.uuidString.lowercased()
        guard selected.account == pinnedAnchor, selected.destinationOrigin == destination.origin,
              selected.destinationAccountId == target, selected.requestId == requestID,
              selected.requiredFeatures == requiredFeatures else { throw AccountEnrollmentError.invalidArtifact }
        let pin = MoveDestination(origin: destination.origin, relayAccountId: target, signingKey: destination.signingKey,
            requestId: requestID, requiredFeatures: requiredFeatures)
        return try run(.authorityRequest, input: MoveAuthorizationInput(ticket: ticket, destination: pin, issuer: issuer, grant: grant))
    }

    public func abortMoveSource(
        ticket: SignedAccountEnrollment, destination: CloudflareRelayClient.MoveSigningIdentity,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let selected = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        guard selected.account == pinnedAnchor, selected.destinationOrigin == destination.origin else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let digest = try ticket.digest(AccountRelayMoveTicket.self)
        let signed = try SignedAccountEnrollment(MoveAbortRequest(account: pinnedAnchor,
            actor: EnrollmentSigningIdentity(actor.publicKey), requestId: selected.requestId, ticketDigest: digest), signer: actor)
        let receipt: SignedAccountEnrollment = try run(.authorityRequest,
            input: AuthorityRequest(operation: "abort-relay-move-source", request: signed))
        let approved = try receipt.verify(MoveAbortReceipt.self, signer: authority)
        guard approved.account == pinnedAnchor, approved.previous == selected.previous,
              approved.requestId == selected.requestId, approved.sourceOrigin == selected.sourceOrigin,
              approved.ticketDigest == digest else { throw AccountEnrollmentError.invalidArtifact }
        return receipt
    }

    /// Call after the actor has approved the prepared move. Committing advances the location.
    public func commitMove(
        ticket: SignedAccountEnrollment, destination: CloudflareRelayClient.MoveSigningIdentity, destinationAccountID: UUID,
        sourceFence: SignedAccountEnrollment, source: CloudflareRelayClient.MoveSigningIdentity, prepared: SignedAccountEnrollment,
        previousLocation: SignedAccountEnrollment, knownMembership: EnrollmentMembershipCheckpoint,
        requestID: String, requiredFeatures: [String], binding: EnrollmentAccountBinding, pinnedAnchor: String,
        signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let previous = try previousLocation.verify(EnrollmentRelayLocation.self, signer: authority)
        let selected = try ticket.verify(AccountRelayMoveTicket.self, signer: destination.signingKey)
        let cut = try sourceFence.verify(AccountRelayMoveSourceFence.self, signer: source.signingKey)
        let ready = try prepared.verify(AccountRelayMovePrepared.self, signer: destination.signingKey)
        let target = destinationAccountID.uuidString.lowercased()
        let ticketDigest = try ticket.digest(AccountRelayMoveTicket.self)
        let fenceDigest = try sourceFence.digest(AccountRelayMoveSourceFence.self)
        let previousDigest = try previousLocation.digest(EnrollmentRelayLocation.self)
        guard [previous.account, selected.account, cut.account, ready.account].allSatisfy({ $0 == pinnedAnchor }),
              [selected.previous, cut.previous, ready.previous].allSatisfy({ $0 == previousDigest }),
              [selected.requestId, cut.requestId, ready.requestId].allSatisfy({ $0 == requestID }),
              [previous.relayOrigin, selected.sourceOrigin, cut.sourceOrigin].allSatisfy({ $0 == source.origin }),
              previous.relayAccountId == cut.sourceAccountId, selected.destinationOrigin == destination.origin,
              ready.destinationOrigin == destination.origin, selected.destinationAccountId == target,
              ready.destinationAccountId == target, selected.requiredFeatures == requiredFeatures, cut.ticketDigest == ticketDigest,
              ready.ticketDigest == ticketDigest, ready.fenceDigest == fenceDigest, ready.authorizationDigest == cut.authorizationDigest,
              [ready.directoryReceiptDigest, ready.snapshotDigest].allSatisfy(CloudflareRelayFrame.isDigest),
              ready.membershipSequence == knownMembership.sequence, ready.membershipHead == knownMembership.digest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let approval = MoveFinalApproval(account: pinnedAnchor, actor: EnrollmentSigningIdentity(actor.publicKey),
            fenceDigest: fenceDigest, manifestDigest: ready.manifestDigest, preparedDigest: try prepared.digest(AccountRelayMovePrepared.self),
            previous: previousDigest, requestId: requestID, sourceSigningKey: source.signingKey, ticketDigest: ticketDigest)
        let pin = MoveDestination(origin: destination.origin, relayAccountId: target, signingKey: destination.signingKey,
            requestId: requestID, requiredFeatures: requiredFeatures)
        let input = MoveCommitInput.Input(ticket: ticket, destination: pin, sourceFence: sourceFence, prepared: prepared,
            approval: try SignedAccountEnrollment(approval, signer: actor))
        let receipt: SignedAccountEnrollment = try run(.authorityRequest, input: MoveCommitInput(input: input))
        let next = try AccountRelayMoveCommit.verifiedContinuation(receipt, following: previousLocation, binding: binding,
            pinnedAnchor: pinnedAnchor, knownMembership: knownMembership)
        let committed = try receipt.verify(AccountRelayMoveCommit.self, signer: authority)
        guard next.relayOrigin == destination.origin, next.relayAccountId == target, committed.requestId == requestID,
              committed.ticketDigest == ticketDigest, committed.fenceDigest == fenceDigest, committed.manifestDigest == ready.manifestDigest,
              committed.preparedDigest == approval.preparedDigest,
              committed.directoryReceiptDigest == ready.directoryReceiptDigest,
              committed.snapshotDigest == ready.snapshotDigest else { throw AccountEnrollmentError.invalidArtifact }
        return receipt
    }

    public func issueMoveInstallation(
        challenge: CloudflareRelayClient.MoveInstallationChallenge, commit signedCommit: SignedAccountEnrollment,
        ticket: SignedAccountEnrollment, transfer: AccountRelayMoveSealer.Transfer, directorySection: String,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let commit = try signedCommit.verify(AccountRelayMoveCommit.self, signer: authority)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authority)
        guard commit.account == pinnedAnchor, location.account == pinnedAnchor,
              try signedCommit.digest(AccountRelayMoveCommit.self) == challenge.commitDigest,
              try ticket.digest(AccountRelayMoveTicket.self) == commit.ticketDigest,
              transfer.requestId == commit.requestId, transfer.ticketDigest == commit.ticketDigest,
              transfer.directoryReceiptDigest == commit.directoryReceiptDigest, transfer.snapshotDigest == commit.snapshotDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let proof = MoveInstallation(account: pinnedAnchor, challenge: challenge.challenge, commitDigest: challenge.commitDigest,
            destinationAccountId: location.relayAccountId, destinationOrigin: location.relayOrigin, expiresAt: challenge.expiresAt,
            membershipHead: commit.membershipHead, membershipSequence: commit.membershipSequence, sections: transfer.sectionDigests)
        let request = try SignedAccountEnrollment(MoveInstallationRequest(actor: EnrollmentSigningIdentity(actor.publicKey), proof: proof),
            signer: actor)
        let receipt: SignedAccountEnrollment = try run(.issueMoveInstallation, input: MoveInstallationInput(
            commit: signedCommit, directorySection: directorySection, request: request, ticket: ticket))
        guard try receipt.verify(MoveInstallation.self, signer: authority) == proof else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    public func issueRecoveryMoveInstallation(
        challenge: CloudflareRelayClient.MoveInstallationChallenge, commit signedCommit: SignedAccountEnrollment,
        manifest: AccountRelayRecoveryManifest, binding: EnrollmentAccountBinding, pinnedAnchor: String,
        signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let commit = try signedCommit.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authority)
        guard commit.account == pinnedAnchor, location.account == pinnedAnchor, manifest.account == pinnedAnchor,
              try signedCommit.digest(AccountRelayRecoveryCommit.self) == challenge.commitDigest,
              try manifest.validatedDigest() == commit.manifestDigest, manifest.ticketDigest == commit.ticketDigest,
              manifest.inboxGeneration == commit.inboxGeneration,
              try manifest.installationSnapshotDigest() == commit.snapshotDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let proof = MoveInstallation(account: pinnedAnchor, challenge: challenge.challenge, commitDigest: challenge.commitDigest,
            destinationAccountId: location.relayAccountId, destinationOrigin: location.relayOrigin, expiresAt: challenge.expiresAt,
            membershipHead: commit.membershipHead, membershipSequence: commit.membershipSequence, sections: manifest.installationSections)
        let request = try SignedAccountEnrollment(MoveInstallationRequest(actor: EnrollmentSigningIdentity(actor.publicKey), proof: proof),
            signer: actor)
        let receipt: SignedAccountEnrollment = try run(.authorityRequest, input: RecoveryInstallationCommand(
            input: .init(commit: signedCommit, manifest: manifest, request: request)))
        guard try receipt.verify(MoveInstallation.self, signer: authority) == proof else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    public func issueMoveActivation(
        challenge: CloudflareRelayClient.MoveActivationChallenge, commit signedCommit: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let commit = try signedCommit.verify(AccountRelayMoveCommit.self, signer: authority)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authority)
        guard commit.account == pinnedAnchor, location.account == pinnedAnchor,
              try signedCommit.digest(AccountRelayMoveCommit.self) == challenge.commitDigest,
              try commit.location.digest(EnrollmentRelayLocation.self) == challenge.locationDigest,
              challenge.inboxGeneration == commit.inboxGeneration,
              challenge.directoryReceiptDigest == commit.directoryReceiptDigest, challenge.snapshotDigest == commit.snapshotDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let proof = AccountRelayMoveActivation(account: pinnedAnchor, challenge: challenge.challenge, commitDigest: challenge.commitDigest,
            destinationAccountId: location.relayAccountId, destinationOrigin: location.relayOrigin,
            directoryReceiptDigest: challenge.directoryReceiptDigest, expiresAt: challenge.expiresAt,
            inboxGeneration: commit.inboxGeneration, locationDigest: challenge.locationDigest,
            membershipHead: commit.membershipHead, membershipSequence: commit.membershipSequence, snapshotDigest: challenge.snapshotDigest)
        let request = try SignedAccountEnrollment(MoveActivationRequest(actor: EnrollmentSigningIdentity(actor.publicKey), proof: proof),
            signer: actor)
        let receipt: SignedAccountEnrollment = try run(.authorityRequest, input: AuthorityRequest(
            operation: "issue-move-activation", request: request, commit: signedCommit))
        guard try receipt.verify(AccountRelayMoveActivation.self, signer: authority) == proof else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    public func issueRecoveryMoveActivation(
        challenge: CloudflareRelayClient.MoveActivationChallenge, commit signedCommit: SignedAccountEnrollment,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, signedBy actor: Curve25519.Signing.PrivateKey
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let commit = try signedCommit.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try commit.location.verify(EnrollmentRelayLocation.self, signer: authority)
        let commitDigest = try signedCommit.digest(AccountRelayRecoveryCommit.self)
        guard commit.account == pinnedAnchor, location.account == pinnedAnchor,
              let generation = challenge.inboxGeneration, CloudflareRelayFrame.isDigest(generation),
              challenge.commitDigest == commitDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let activation = AccountRelayMoveActivation(account: pinnedAnchor, challenge: challenge.challenge, commitDigest: challenge.commitDigest,
            destinationAccountId: location.relayAccountId, destinationOrigin: location.relayOrigin,
            directoryReceiptDigest: challenge.directoryReceiptDigest, expiresAt: challenge.expiresAt,
            inboxGeneration: nil, locationDigest: challenge.locationDigest,
            membershipHead: commit.membershipHead, membershipSequence: commit.membershipSequence, snapshotDigest: challenge.snapshotDigest)
        let proof = AccountRelayRecoveryActivation(activation: activation, inboxGeneration: generation)
        guard try proof.matches(commit: commit, commitDigest: commitDigest, location: location) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let request = try SignedAccountEnrollment(RecoveryMoveActivationRequest(actor: EnrollmentSigningIdentity(actor.publicKey), proof: proof),
            signer: actor)
        let receipt: SignedAccountEnrollment = try run(.authorityRequest, input: AuthorityRequest(
            operation: "issue-recovery-move-activation", request: request, commit: signedCommit))
        guard try receipt.verify(AccountRelayRecoveryActivation.self, signer: authority) == proof else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    /// Completes destination installation after the ordering authority has committed.
    /// A retry can continue from the destination's durable acknowledgement progress.
    public func completeCommittedMove(
        _ committed: SignedAccountEnrollment, previousLocation: SignedAccountEnrollment, ticket: SignedAccountEnrollment,
        transfer: AccountRelayMoveSealer.Transfer, directorySection: String, destination: CloudflareRelayClient,
        signedIn session: CloudflareRelayClient.Session, identity: CloudflareRelayClient.MoveSigningIdentity,
        binding: EnrollmentAccountBinding, pinnedAnchor: String, knownMembership: EnrollmentMembershipCheckpoint,
        signedBy actor: Curve25519.Signing.PrivateKey
    ) async throws -> CloudflareRelayClient.MoveActivationStatus {
        let location = try AccountRelayMoveCommit.verifiedContinuation(committed, following: previousLocation, binding: binding,
            pinnedAnchor: pinnedAnchor, knownMembership: knownMembership)
        let ordered = try committed.read(AccountRelayMoveCommit.self)
        guard transfer.directoryReceiptDigest == ordered.directoryReceiptDigest, transfer.snapshotDigest == ordered.snapshotDigest else {
            throw AccountEnrollmentError.invalidArtifact
        }
        guard location.relayOrigin == identity.origin, location.relayOrigin == destination.relay.canonicalOrigin,
              location.relayAccountId == session.accountId.uuidString.lowercased() else { throw RemoteError.wrongPeer }
        let digest = try await destination.recordMoveCommit(signedIn: session, commit: committed, previousLocation: previousLocation)
        let activation: CloudflareRelayClient.MoveActivationChallenge
        do {
            activation = try await destination.moveActivationChallenge(signedIn: session, commitDigest: digest)
        } catch RemoteError.server(status: 409) {
            var remaining = 32_769
            while true {
                try Task.checkCancellation()
                let challenge = try await destination.moveInstallationChallenge(signedIn: session, commitDigest: digest)
                let authorized = try issueMoveInstallation(challenge: challenge, commit: committed, ticket: ticket,
                    transfer: transfer, directorySection: directorySection, binding: binding, pinnedAnchor: pinnedAnchor, signedBy: actor)
                let installed = try await destination.installMove(signedIn: session, authorization: authorized)
                guard installed.commitDigest == digest else { throw RemoteError.invalidResponse }
                if let snapshot = installed.snapshotDigest {
                    let ready = try await destination.moveActivationChallenge(signedIn: session, commitDigest: digest)
                    guard snapshot == ordered.snapshotDigest, snapshot == ready.snapshotDigest else { throw RemoteError.invalidResponse }
                    activation = ready
                    break
                }
                guard let count = installed.acknowledgementsRemaining, count > 0, count < remaining else {
                    throw RemoteError.invalidResponse
                }
                remaining = count
            }
        }
        let authorized = try issueMoveActivation(challenge: activation, commit: committed, binding: binding,
            pinnedAnchor: pinnedAnchor, signedBy: actor)
        let activated = try await destination.activateMove(signedIn: session, authorization: authorized, commit: committed,
            destination: identity, binding: binding, pinnedAnchor: pinnedAnchor)
        let account = try CloudflareRelayAccount(id: session.accountId, anchor: pinnedAnchor)
        _ = try await destination.synchronizeMovedRoutingRemovals(account: account, signedIn: session,
            binding: binding, authority: self)
        return activated
    }

    /// Resumes a committed recovery through destination activation for reconciliation.
    public func completeCommittedRecoveryMove(
        _ committed: SignedAccountEnrollment, previousLocation: SignedAccountEnrollment, manifest: AccountRelayRecoveryManifest,
        destination: CloudflareRelayClient, signedIn session: CloudflareRelayClient.Session,
        identity: CloudflareRelayClient.MoveSigningIdentity, binding: EnrollmentAccountBinding, pinnedAnchor: String,
        knownMembership: EnrollmentMembershipCheckpoint, signedBy actor: Curve25519.Signing.PrivateKey
    ) async throws -> CloudflareRelayClient.MoveActivationStatus {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let ordered = try committed.verify(AccountRelayRecoveryCommit.self, signer: authority)
        let location = try ordered.location.verify(EnrollmentRelayLocation.self, signer: authority)
        let digest = try committed.digest(AccountRelayRecoveryCommit.self)
        _ = try RelayRecoveryInboxGeneration(commit: committed, selectedLocation: ordered.location, binding: binding, pinnedAnchor: pinnedAnchor)
        try ordered.validatePredecessor(previousLocation, successor: location, authority: authority, knownMembership: knownMembership)
        guard manifest.account == pinnedAnchor, manifest.ticketDigest == ordered.ticketDigest,
              manifest.membershipCheckpoint.digest == ordered.membershipHead,
              manifest.membershipCheckpoint.sequence == ordered.membershipSequence,
              try manifest.validatedDigest() == ordered.manifestDigest,
              try manifest.installationSnapshotDigest() == ordered.snapshotDigest else {
            throw AccountEnrollmentError.invalidCheckpoint
        }
        guard location.relayOrigin == identity.origin, location.relayOrigin == destination.relay.canonicalOrigin,
              location.relayAccountId == session.accountId.uuidString.lowercased() else { throw RemoteError.wrongPeer }

        let activation: CloudflareRelayClient.MoveActivationChallenge
        do {
            activation = try await destination.moveActivationChallenge(signedIn: session, commitDigest: digest)
        } catch RemoteError.server(status: 409) {
            _ = try await destination.recordRecoveryMoveCommit(signedIn: session, commit: committed, previousLocation: previousLocation)
            let challenge = try await destination.moveInstallationChallenge(signedIn: session, commitDigest: digest)
            let proof = try issueRecoveryMoveInstallation(challenge: challenge, commit: committed, manifest: manifest,
                binding: binding, pinnedAnchor: pinnedAnchor, signedBy: actor)
            _ = try await destination.installRecoveryMove(signedIn: session, authorization: proof, commit: committed,
                manifest: manifest, binding: binding)
            activation = try await destination.moveActivationChallenge(signedIn: session, commitDigest: digest)
        }
        let proof = try issueRecoveryMoveActivation(challenge: activation, commit: committed,
            binding: binding, pinnedAnchor: pinnedAnchor, signedBy: actor)
        return try await destination.activateRecoveryMove(signedIn: session, authorization: proof, commit: committed,
            destination: identity, binding: binding, pinnedAnchor: pinnedAnchor)
    }

    public func initializeRelayLocation(
        relay: RelayEndpoint, relayAccountID: UUID, signedBy founder: Curve25519.Signing.PrivateKey,
        binding: EnrollmentAccountBinding, pinnedAnchor: String
    ) throws -> SignedAccountEnrollment {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let request = InitializeEnrollmentRelayLocation(account: pinnedAnchor,
            relayOrigin: relay.canonicalOrigin, relayAccountId: relayAccountID.uuidString.lowercased())
        guard EnrollmentRelayLocation.accepts(origin: request.relayOrigin, accountID: request.relayAccountId) else {
            throw AccountEnrollmentError.invalidArtifact
        }
        let signed = try SignedAccountEnrollment(request, signer: founder)
        let receipt: SignedAccountEnrollment = try run(.authorityRequest,
            input: AuthorityRequest(operation: "initialize-relay-location", request: signed))
        let location = try receipt.verify(EnrollmentRelayLocation.self, signer: authority)
        guard location.account == pinnedAnchor, location.sequence == 0, location.previous == pinnedAnchor,
              location.relayOrigin == request.relayOrigin, location.relayAccountId == request.relayAccountId else {
            throw AccountEnrollmentError.invalidArtifact
        }
        return receipt
    }

    public func relayLocation(
        binding: EnrollmentAccountBinding, pinnedAnchor: String
    ) throws -> SignedAccountEnrollment? {
        let authority = try binding.verifiedAuthority(pinnedAnchor: pinnedAnchor)
        let receipt: SignedAccountEnrollment? = try run(.authorityRequest,
            input: AuthorityRequest(operation: "relay-location"))
        if let receipt {
            let location = try receipt.verify(EnrollmentRelayLocation.self, signer: authority)
            guard location.account == pinnedAnchor else { throw AccountEnrollmentError.wrongAccount }
            guard EnrollmentRelayLocation.accepts(origin: location.relayOrigin, accountID: location.relayAccountId) else {
                throw AccountEnrollmentError.invalidArtifact
            }
        }
        return receipt
    }

    func routingRemovals(after checkpoint: EnrollmentMembershipCheckpoint) throws -> SignedAccountEnrollment {
        try run(.authorityRequest, input: RoutingRemovalsRequest(after: checkpoint))
    }

    public func events(after sequence: Int64) throws -> [SignedAccountEnrollment] {
        try run(.authorityRequest, input: AuthorityRequest(operation: "events", after: sequence))
    }

    func events(after checkpoint: EnrollmentMembershipCheckpoint, pinnedAnchor: String) throws -> [SignedAccountEnrollment] {
        try run(.authorityRequest, input: AuthorityRequest(operation: "events", after: checkpoint.sequence,
            scope: MembershipEventScope(account: pinnedAnchor, digest: checkpoint.digest)))
    }

    func relayWriteLeaseCommand<T: Decodable & Sendable>(_ input: some Encodable & Sendable) throws -> T {
        try run(.authorityRequest, input: input)
    }

    private func run<T: Decodable>(
        _ operation: Operation, input: (any Encodable)? = nil, uncertainExportID: String? = nil
    ) throws -> T {
        guard executable.isFileURL, stateDirectory.isFileURL else { throw AccountEnrollmentError.localAuthorityFailed }
        let bytes = try input.map { try JSONEncoder().encode($0) } ?? Data()
        guard bytes.count <= operation.inputLimit else { throw AccountEnrollmentError.invalidArtifact }
        let process = Process()
        let request = Pipe()
        let response = Pipe()
        let writer = request.fileHandleForWriting
        let reader = response.fileHandleForReading
        let inputFD = writer.fileDescriptor
        let outputFD = reader.fileDescriptor
        guard fcntl(inputFD, F_SETNOSIGPIPE, 1) == 0,
              fcntl(inputFD, F_SETFL, O_NONBLOCK) == 0,
              fcntl(outputFD, F_SETFL, O_NONBLOCK) == 0 else {
            throw AccountEnrollmentError.localAuthorityFailed
        }
        let completion = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["enrollment", operation.rawValue, stateDirectory.path]
        process.standardInput = request
        process.standardOutput = response
        process.terminationHandler = { @Sendable _ in completion.signal() }
        try process.run()
        defer {
            // The helper can be stuck inside a filesystem operation. Do not wait for
            // shutdown here or a blocked mount can hold the per-account operation turn.
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
        }
        let deadline = ContinuousClock.now.advanced(by: processTimeout)
        do {
            try bytes.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return }
                var offset = 0
                while offset < buffer.count {
                    try Self.waitForPipe(inputFD, events: POLLOUT, until: deadline)
                    let count = Darwin.write(inputFD, start.advanced(by: offset), buffer.count - offset)
                    if count > 0 { offset += count }
                    else if count == 0 || !Self.retryablePipeError { throw AccountEnrollmentError.localAuthorityFailed }
                }
            }
            try writer.close()

            var result = Data()
            var chunk = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                try Self.waitForPipe(outputFD, events: POLLIN, until: deadline)
                let count = Darwin.read(outputFD, &chunk, chunk.count)
                if count == 0 { break }
                if count < 0 {
                    guard Self.retryablePipeError else { throw AccountEnrollmentError.localAuthorityFailed }
                    continue
                }
                // A membership page can carry 128 signed statements.
                guard result.count + count <= 8 * 1024 * 1024 else { throw AccountEnrollmentError.invalidArtifact }
                result.append(contentsOf: chunk.prefix(count))
            }
            let wait = ContinuousClock.now.duration(to: deadline).components
            let nanoseconds = wait.seconds * 1_000_000_000 + wait.attoseconds / 1_000_000_000
            guard completion.wait(timeout: .now() + .nanoseconds(max(0, Int(nanoseconds)))) == .success,
                  process.terminationStatus == 0 else {
                throw AccountEnrollmentError.localAuthorityFailed
            }
            return try JSONDecoder().decode(T.self, from: result)
        } catch {
            if let uncertainExportID { throw AccountEnrollmentError.deploymentExportUncertain(uncertainExportID) }
            throw error
        }
    }

    private static func waitForPipe(_ fd: Int32, events: Int32, until deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let milliseconds = remaining.seconds * 1_000 + remaining.attoseconds / 1_000_000_000_000_000
            guard milliseconds >= 0, ContinuousClock.now < deadline else {
                throw AccountEnrollmentError.localAuthorityFailed
            }
            let result = poll(&descriptor, 1, Int32(milliseconds + 1))
            if result > 0 { return }
            guard result == 0 || errno == EINTR else { throw AccountEnrollmentError.localAuthorityFailed }
        }
    }

    private static var retryablePipeError: Bool { errno == EINTR || errno == EAGAIN }
}
#endif
