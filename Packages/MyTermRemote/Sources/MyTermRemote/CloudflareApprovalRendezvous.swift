import CryptoKit
import Foundation
import os

/// A single request owned locally by one participant. The relay carries public PAKE inputs
/// and opaque TLS records while the human-entered code stays in the native context.
public actor CloudflareApprovalRendezvous {
    private static let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "relay-approval")
    private static let maximumPrivateRecord = 48_000
    private static let maximumRelayBytes = 2 * 1024 * 1024
    public nonisolated let rendezvousID: String
    public nonisolated let approvalCode: EndpointApprovalCode
    public private(set) var preparedServerEndpointID: String?

    private enum Participant {
        case applicant(CloudflareRelayClient.Session)
        case approver(CloudflareRelayAccount)

        var purpose: CloudflareRelayEndpointKey.Purpose {
            switch self { case .applicant: .approvalApplicant; case .approver: .approvalApprover }
        }

        var accountID: UUID {
            switch self { case .applicant(let session): session.accountId; case .approver(let account): account.id }
        }

        var applicant: Bool { if case .applicant = self { true } else { false } }
    }

    private struct Hello: Codable, Equatable {
        let identity: EnrollmentSigningIdentity
        let agreementKey: String

        func agreement() throws -> P256.KeyAgreement.PublicKey {
            guard let key = Data(base64URL: agreementKey), key.count == 65, key.base64URL == agreementKey else {
                throw RemoteError.invalidMessage
            }
            return try P256.KeyAgreement.PublicKey(x963Representation: key)
        }
    }

    private struct State: Decodable, Sendable {
        let applicant: String
        let applicantHello: String
        let expiresAt: Int64
        let closed: Bool
        let attempt: Int?
        let approver: String?
        let approverKind: EndpointApprovalBinding.ApproverRole?
        let approverHello: String?
    }

    private struct Request: Encodable {
        let endpointId: String
        let signingKey: String?
        let rendezvousId: String
        let operation: String
        var hello: String?
        var attempt: Int?
        var sequence: Int?
        var frame: String?
    }

    private struct FrameReceipt: Decodable, Sendable {
        let sequence: Int
        let frame: String?
    }

    private struct AttemptReceipt: Decodable, Sendable { let attempt: Int }

    private let relay: CloudflareRelayClient
    private let participant: Participant
    private let identity: Curve25519.Signing.PrivateKey
    private let agreement: P256.KeyAgreement.PrivateKey
    private let endpointKey: CloudflareRelayEndpointKey
    private let request: EndpointApprovalAttempt
    private let deadline = ContinuousClock.now.advanced(by: .seconds(300))
    private var anchor: String?
    private var attempt: Int?
    private var expiresAt: Date?
    private var nextSend = 1
    private var nextReceive = 1
    private var relayedBytes = 0
    private var tls: EndpointApprovalTLS?
    private var busy = false

    public init(relay: CloudflareRelayClient, applicant session: CloudflareRelayClient.Session,
                signingKey: Curve25519.Signing.PrivateKey, agreementKey: P256.KeyAgreement.PrivateKey) throws {
        let request = EndpointApprovalAttempt()
        self.request = request
        rendezvousID = request.rendezvousID
        approvalCode = request.code
        self.relay = relay
        participant = .applicant(session)
        identity = signingKey
        agreement = agreementKey
        endpointKey = try CloudflareRelayEndpointKey(rawRepresentation: signingKey.rawRepresentation)
    }

    public init(relay: CloudflareRelayClient, approver account: CloudflareRelayAccount, rendezvousID: String,
                code: EndpointApprovalCode, signingKey: Curve25519.Signing.PrivateKey,
                agreementKey: P256.KeyAgreement.PrivateKey) throws {
        request = try EndpointApprovalAttempt(approving: rendezvousID, code: code)
        self.rendezvousID = rendezvousID
        approvalCode = code
        self.relay = relay
        participant = .approver(account)
        anchor = account.anchor
        identity = signingKey
        agreement = agreementKey
        endpointKey = try CloudflareRelayEndpointKey(rawRepresentation: signingKey.rawRepresentation)
    }

    /// Publish the applicant's public identity and agreement key before displaying their request.
    public func publishApplicant() async throws {
        try beginOperation()
        defer { busy = false }
        guard participant.applicant, attempt == nil else { throw RemoteError.replayedMessage }
        let hello = try JSONEncoder().encode(localHello).base64URL
        let state: State = try await action(.init(endpointId: endpointKey.endpointID, signingKey: endpointKey.publicKey.base64URL,
            rendezvousId: rendezvousID, operation: "open", hello: hello))
        guard state.applicant == endpointKey.endpointID, state.applicantHello == hello, !state.closed else { throw RemoteError.wrongPeer }
    }

    /// Drive the actual relay exchange through role-bound SPAKE2 confirmation and mutual TLS.
    public func authenticate() async throws -> EndpointApprovalBinding {
        try beginOperation()
        defer { busy = false }
        guard tls == nil, attempt == nil else { throw RemoteError.replayedMessage }
        let state = try await selectAttempt()
        guard let attempt = state.attempt, (1...5).contains(attempt), let anchor,
              let approver = state.approver, let approverHello = state.approverHello, let kind = state.approverKind,
              !state.closed else { throw RemoteError.invalidResponse }
        let applicant = try decodeHello(state.applicantHello, endpoint: state.applicant)
        let selected = try decodeHello(approverHello, endpoint: approver)
        guard (participant.applicant ? applicant : selected) == localHello else { throw RemoteError.wrongPeer }
        let binding = try EndpointApprovalBinding(accountAnchor: anchor, relay: relay.relay,
            relayAccountID: participant.accountID, rendezvousID: rendezvousID, applicant: applicant.identity,
            approver: selected.identity, approverRole: kind, applicantAgreementKey: applicant.agreement(),
            approverAgreementKey: selected.agreement())
        self.attempt = attempt
        expiresAt = Date(timeIntervalSince1970: Double(state.expiresAt) / 1_000)
        nextSend = 1
        nextReceive = 1
        try await sendOpaque(request.beginExchange(binding: binding))
        let peerMessage = try await receiveOpaque()
        try await sendOpaque(request.confirmation(for: peerMessage))
        let confirmed = try request.verifyPeer(try await receiveOpaque())
        let channel = try confirmed.openTLS(identity: identity)
        var step = try channel.pump()
        for _ in 0..<16 {
            guard step.plaintext.isEmpty, !step.peerClosed else { throw RemoteError.wrongPeer }
            if !step.outgoing.isEmpty { try await sendOpaque(step.outgoing) }
            if step.authenticated { tls = channel; return binding }
            step = try channel.pump(try await receiveOpaque())
        }
        throw RemoteError.invalidMessage
    }

    public func sendApplicantRegistration(deviceName: String? = nil) async throws {
        try beginOperation()
        defer { busy = false }
        guard let tls, let expiresAt, participant.applicant else { throw RemoteError.authenticationRequired }
        try tls.sendApplicantRegistration(expiresAt: expiresAt, identity: identity, agreement: agreement,
                                          deviceName: deviceName)
        try await flush(tls)
    }

    #if os(macOS)
    public func registerApplicant(in authority: LocalEnrollmentAuthorityClient) async throws -> EndpointApprovalTLS.PendingApprovalApplicant {
        try beginOperation()
        defer { busy = false }
        guard let tls, !participant.applicant else { throw RemoteError.authenticationRequired }
        while true {
            let step = try tls.receiveApplicant(try await receiveOpaque())
            if !step.outgoing.isEmpty { try await sendOpaque(step.outgoing) }
            if let applicant = step.applicant { return try await applicant.register(in: authority, identity: identity) }
        }
    }
    #endif

    /// Transfer one private application record over the authenticated TLS channel.
    public func sendPrivateRecord(_ bytes: Data) async throws {
        try beginOperation()
        defer { busy = false }
        guard let tls else { throw RemoteError.authenticationRequired }
        guard !bytes.isEmpty, bytes.count <= Self.maximumPrivateRecord else { throw RemoteError.messageTooLarge }
        var length = UInt32(bytes.count).bigEndian
        var record = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        record.append(bytes)
        try tls.send(record)
        try await flush(tls)
    }

    public func receivePrivateRecord() async throws -> Data {
        try beginOperation()
        defer { busy = false }
        guard let tls else { throw RemoteError.authenticationRequired }
        var record = Data()
        while true {
            let step = try tls.pump(try await receiveOpaque())
            if !step.outgoing.isEmpty { try await sendOpaque(step.outgoing) }
            guard step.authenticated, !step.peerClosed,
                  record.count + step.plaintext.count <= Self.maximumPrivateRecord + 4 else {
                throw RemoteError.invalidMessage
            }
            record.append(step.plaintext)
            if record.count < 4 { continue }
            let length = record.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximumPrivateRecord).contains(length), record.count <= length + 4 else { throw RemoteError.invalidMessage }
            if record.count == length + 4 { return record.dropFirst(4) }
        }
    }

    public func abandon() async throws {
        try beginOperation()
        defer { busy = false }
        guard let attempt else { return }
        let result: AttemptReceipt = try await action(requestFor("abandon", attempt: attempt))
        guard result.attempt == attempt else { throw RemoteError.invalidResponse }
        tls = nil
        self.attempt = nil
    }

    private var localHello: Hello {
        Hello(identity: EnrollmentSigningIdentity(identity.publicKey), agreementKey: agreement.publicKey.x963Representation.base64URL)
    }

    private func selectAttempt() async throws -> State {
        if !participant.applicant {
            var body = requestFor("join")
            body.hello = try JSONEncoder().encode(localHello).base64URL
            return try await action(body)
        }
        while true {
            let state: State = try await action(requestFor("inspect"))
            guard !state.closed else { throw RemoteError.replayedMessage }
            if state.approver != nil { return state }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func decodeHello(_ encoded: String, endpoint: String) throws -> Hello {
        guard let bytes = Data(base64URL: encoded), bytes.count <= 1_024, bytes.base64URL == encoded else {
            throw RemoteError.invalidMessage
        }
        let hello = try JSONDecoder().decode(Hello.self, from: bytes)
        guard try hello.identity.id == endpoint else { throw RemoteError.wrongPeer }
        return hello
    }

    private func flush(_ tls: EndpointApprovalTLS) async throws {
        let step = try tls.pump()
        guard step.authenticated, step.plaintext.isEmpty, !step.outgoing.isEmpty else { throw RemoteError.invalidMessage }
        try await sendOpaque(step.outgoing)
    }

    private func sendOpaque(_ bytes: Data) async throws {
        guard let attempt, !bytes.isEmpty, bytes.count <= 69_632 else { throw RemoteError.invalidMessage }
        guard nextSend <= 128, relayedBytes + bytes.count <= Self.maximumRelayBytes else { throw RemoteError.messageTooLarge }
        let body = requestFor("send", attempt: attempt, sequence: nextSend, frame: bytes.base64URL)
        let reply: FrameReceipt
        do { reply = try await action(body) }
        catch RemoteError.offline { reply = try await action(body) }
        catch RemoteError.timedOut { reply = try await action(body) }
        guard reply.sequence == nextSend else { throw RemoteError.invalidResponse }
        relayedBytes += bytes.count
        nextSend += 1
    }

    private func receiveOpaque() async throws -> Data {
        guard let attempt else { throw RemoteError.authenticationRequired }
        guard nextReceive <= 128 else { throw RemoteError.messageTooLarge }
        while true {
            let reply: FrameReceipt = try await action(requestFor("receive", attempt: attempt, sequence: nextReceive))
            guard reply.sequence == nextReceive else { throw RemoteError.invalidResponse }
            if let frame = reply.frame {
                guard let bytes = Data(base64URL: frame), !bytes.isEmpty, bytes.count <= 69_632, bytes.base64URL == frame else {
                    throw RemoteError.invalidMessage
                }
                guard relayedBytes + bytes.count <= Self.maximumRelayBytes else { throw RemoteError.messageTooLarge }
                relayedBytes += bytes.count
                nextReceive += 1
                return bytes
            }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private func beginOperation() throws {
        guard !busy else { throw RemoteError.replayedMessage }
        busy = true
    }

    private func requestFor(_ operation: String, attempt: Int? = nil, sequence: Int? = nil, frame: String? = nil) -> Request {
        Request(endpointId: endpointKey.endpointID, signingKey: participant.applicant ? endpointKey.publicKey.base64URL : nil,
                rendezvousId: rendezvousID, operation: operation, attempt: attempt, sequence: sequence, frame: frame)
    }

    private func action<T: Decodable & Sendable>(_ input: Request) async throws -> T {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline, expiresAt.map({ $0 > Date() }) ?? true else { throw RemoteError.expiredPairing }
        let body = try JSONEncoder().encode(input)
        switch participant {
        case .applicant(let session):
            let reply: (value: T, anchor: String) = try await relay.actForApprovalApplicant(session: session, key: endpointKey,
                                                                                          expectedAnchor: anchor, body: body)
            anchor = reply.anchor
            return reply.value
        case .approver(let account):
            return try await relay.act(.approvalApprover, account: account, key: endpointKey, body: body)
        }
    }
}

extension CloudflareApprovalRendezvous {
    private struct Bootstrap: Codable, Sendable {
        let account: EnrollmentAccountBinding
        let location: SignedAccountEnrollment
        let directoryChallenge: SignedAccountEnrollment
        let serverEndpointID: String?
    }

    private struct HistoryPage: Codable, Sendable {
        let events: [SignedAccountEnrollment]
        let complete: Bool
    }

    /// Complete the verified applicant flow and install its real canonical relay route.
    public func completeAsApplicant(
        secrets: any SecretStore,
        deviceName: String? = nil,
        persistAdmission: (@Sendable (EnrollmentAccountBinding, String?) async throws -> Void)? = nil
    ) async throws -> EnrollmentAccountBinding {
        guard participant.applicant, let tls else { throw RemoteError.authenticationRequired }
        let secure = tls.binding
        try await sendApplicantRegistration(deviceName: deviceName)
        let bootstrap = try JSONDecoder().decode(Bootstrap.self, from: await receivePrivateRecord())
        let ordering = try bootstrap.account.verifiedAuthority(pinnedAnchor: secure.accountAnchor)
        let location = try bootstrap.location.verify(EnrollmentRelayLocation.self, signer: ordering)
        guard location.account == secure.accountAnchor, location.relayOrigin == secure.relayOrigin,
              location.relayAccountId == secure.relayAccountID else { throw RemoteError.wrongPeer }
        let possession = try tls.answerDirectoryChallenge(bootstrap.directoryChallenge,
            accountBinding: bootstrap.account, identity: identity, agreement: agreement)
        try await sendPrivateRecord(JSONEncoder().encode(possession))
        let membership = try EnrollmentMembershipStore(secrets: secrets, binding: bootstrap.account,
                                                        pinnedAnchor: secure.accountAnchor)
        try await sendPrivateRecord(JSONEncoder().encode(membership.checkpoint))
        while true {
            let page = try JSONDecoder().decode(HistoryPage.self, from: await receivePrivateRecord())
            if page.complete {
                guard page.events.isEmpty else { throw RemoteError.invalidMessage }
                break
            }
            guard !page.events.isEmpty, page.events.count <= 128 else { throw RemoteError.invalidMessage }
            try await membership.apply(page.events)
        }
        if let serverEndpointID = bootstrap.serverEndpointID {
            let enrolled = try await membership.servers()
            guard try enrolled.contains(where: { server in
                guard server.membership == .canonical, server.request.relayAccess else { return false }
                return try server.request.server.id == serverEndpointID
            }) else { throw RemoteError.wrongPeer }
        }
        let clients = try await membership.approvedClients()
        guard clients.contains(secure.applicant), try await membership.directoryAgreementKeys().contains(where: {
            $0.endpoint == secure.applicant && $0.agreementKey == secure.applicantAgreementKey
        }) else { throw RemoteError.wrongPeer }
        switch secure.approverRole {
        case .client:
            guard clients.contains(secure.approver) else { throw RemoteError.wrongPeer }
        case .server:
            guard try await membership.servers().contains(where: {
                $0.membership == .canonical && $0.request.server == secure.approver
            }) else { throw RemoteError.wrongPeer }
        }
        let account = try CloudflareRelayAccount(id: participant.accountID, anchor: secure.accountAnchor)
        let claim = try await relay.beginCanonicalClientAdmission(account: account, key: endpointKey)
        try await sendPrivateRecord(JSONEncoder().encode(claim.request))
        let grant = try JSONDecoder().decode(SignedAccountEnrollment.self, from: await receivePrivateRecord())
        let submission = try await relay.prepareCanonicalClientAdmission(account: account, key: endpointKey, claim: claim,
            authorization: grant, binding: bootstrap.account, location: bootstrap.location, membership: membership.checkpoint)
        do { try await relay.submitCanonicalClientAdmission(submission) }
        catch RemoteError.offline { try await relay.submitCanonicalClientAdmission(submission) }
        catch RemoteError.timedOut { try await relay.submitCanonicalClientAdmission(submission) }
        try Task.checkCancellation()
        if let persistAdmission {
            // Keep the rendezvous open until the caller has durably stored the admitted identity.
            try await persistAdmission(bootstrap.account, bootstrap.serverEndpointID)
        }
        do { try await finishApplicantRendezvous() }
        catch where persistAdmission != nil {
            // The account is already saved and usable. An abandoned rendezvous expires on the relay.
            Self.logger.notice("Could not close a completed approval rendezvous.")
        }
        preparedServerEndpointID = bootstrap.serverEndpointID
        return bootstrap.account
    }

    private func finishApplicantRendezvous() async throws {
        guard let attempt else { throw RemoteError.authenticationRequired }
        let finished = requestFor("finish", attempt: attempt)
        let receipt: AttemptReceipt
        do { receipt = try await action(finished) }
        catch RemoteError.offline { receipt = try await action(finished) }
        catch RemoteError.timedOut { receipt = try await action(finished) }
        guard receipt.attempt == attempt else { throw RemoteError.invalidResponse }
    }

    #if os(macOS)
    /// Register both signed applicant statements, transfer private history, then issue its scoped grant.
    public func completeAsApprover(in authority: LocalEnrollmentAuthorityClient,
                                   localServerDirectory: URL? = nil) async throws {
        guard !participant.applicant, let secure = tls?.binding else { throw RemoteError.authenticationRequired }
        let accountBinding = try await authority.savedBinding(pinnedAnchor: secure.accountAnchor)
        guard let location = try await authority.relayLocation(binding: accountBinding, pinnedAnchor: secure.accountAnchor) else {
            throw AccountEnrollmentError.wrongAccount
        }
        let serverEndpointID: String?
        if let localServerDirectory {
            serverEndpointID = try await authority.prepareLocalRelayPeer(at: localServerDirectory, binding: accountBinding,
                                                                        location: location)
        } else {
            serverEndpointID = nil
        }
        let pending = try await registerApplicant(in: authority)
        try await sendPrivateRecord(JSONEncoder().encode(Bootstrap(account: accountBinding, location: location,
                                                                  directoryChallenge: pending.challenge,
                                                                  serverEndpointID: serverEndpointID)))
        let response = try JSONDecoder().decode(SignedAccountEnrollment.self, from: await receivePrivateRecord())
        let applicant = try await pending.completeDirectoryRegistration(response, in: authority)
        var checkpoint = try JSONDecoder().decode(EnrollmentMembershipCheckpoint.self, from: await receivePrivateRecord())
        let ordering = try accountBinding.verifiedAuthority(pinnedAnchor: secure.accountAnchor)
        let encoder = JSONEncoder()
        while true {
            let next = try await authority.events(after: checkpoint, pinnedAnchor: secure.accountAnchor)
            if next.isEmpty { break }
            var batch: [SignedAccountEnrollment] = []
            for signed in next {
                let event = try signed.verify(EnrollmentMembershipEvent.self, signer: ordering)
                guard checkpoint.sequence < Int64.max, event.sequence == checkpoint.sequence + 1,
                      event.account == secure.accountAnchor, event.previous == checkpoint.digest else {
                    throw AccountEnrollmentError.invalidCheckpoint
                }
                let larger = batch + [signed]
                if try encoder.encode(HistoryPage(events: larger, complete: false)).count > Self.maximumPrivateRecord {
                    guard !batch.isEmpty else { throw RemoteError.messageTooLarge }
                    try await sendPrivateRecord(encoder.encode(HistoryPage(events: batch, complete: false)))
                    batch = [signed]
                } else { batch = larger }
                checkpoint = try EnrollmentMembershipCheckpoint(sequence: event.sequence, digest: signed.digest(EnrollmentMembershipEvent.self))
            }
            if !batch.isEmpty { try await sendPrivateRecord(encoder.encode(HistoryPage(events: batch, complete: false))) }
        }
        try await sendPrivateRecord(encoder.encode(HistoryPage(events: [], complete: true)))
        let claim = try JSONDecoder().decode(SignedAccountEnrollment.self, from: await receivePrivateRecord())
        let grant = try await applicant.authorizeRouting(claim, in: authority, accountBinding: accountBinding)
        let authorized = try grant.verify(EnrollmentRoutingAuthorization.self, signer: ordering)
        let account = try CloudflareRelayAccount(id: participant.accountID, anchor: secure.accountAnchor)
        let projected = try await relay.synchronizeRoutingRemovals(account: account, key: endpointKey,
                                                                   binding: accountBinding, authority: authority)
        guard projected == checkpoint, authorized.membershipSequence == checkpoint.sequence,
              authorized.membershipHead == checkpoint.digest else { throw AccountEnrollmentError.invalidCheckpoint }
        if let localServerDirectory, let serverEndpointID {
            try await authority.synchronizeRelayMembership(on: localServerDirectory, binding: accountBinding,
                                                           checkpoint: checkpoint, serverEndpointID: serverEndpointID)
        }
        try await sendPrivateRecord(encoder.encode(grant))
    }
    #endif
}
