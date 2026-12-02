import CryptoKit
import Foundation

extension CloudflareRelayClient {
    public struct FrozenMoveStorage: Sendable {
        public let currentState: Data
        public let pendingOperations: Data
        public let inboxAcknowledgements: Data
        public let routingProjection: Data
    }

    /// Reads the exact relay-owned records for a signed source fence. The caller must
    /// include the independently authenticated private account sections when building the move manifest.
    public func readFrozenMoveStorage(
        account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey, fence: SignedAccountEnrollment,
        sourceIdentity: MoveSigningIdentity, binding: EnrollmentAccountBinding, location: SignedAccountEnrollment,
        requestID: String, ticketDigest: String, membership: EnrollmentMembershipCheckpoint
    ) async throws -> FrozenMoveStorage {
        let authority = try binding.verifiedAuthority(pinnedAnchor: account.anchor)
        let selected = try location.verify(EnrollmentRelayLocation.self, signer: authority)
        let cut = try fence.verify(AccountRelayMoveSourceFence.self, signer: sourceIdentity.signingKey)
        guard sourceIdentity.origin == relay.canonicalOrigin, selected.account == account.anchor, cut.account == account.anchor,
              selected.relayOrigin == sourceIdentity.origin, cut.sourceOrigin == sourceIdentity.origin,
              selected.relayAccountId == account.id.uuidString.lowercased(), cut.sourceAccountId == selected.relayAccountId,
              try cut.previous == location.digest(EnrollmentRelayLocation.self),
              cut.requestId == requestID, cut.ticketDigest == ticketDigest,
              [cut.requestId, cut.ticketDigest, cut.authorizationDigest].allSatisfy(CloudflareRelayFrame.isDigest),
              (0...512).contains(cut.pendingOperations), (0...Self.maximumWireInteger).contains(cut.stateRevision) else {
            throw AccountEnrollmentError.invalidCheckpoint
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func read<Page: Decodable>(_ section: String, after: String? = nil) async throws -> Page {
            let request = FrozenStorageRequest(endpointId: key.endpointID, requestId: requestID,
                ticketDigest: ticketDigest, section: section, after: after)
            return try await act(.moveSourceStorage, account: account, key: key, body: encoder.encode(request))
        }
        let state: FrozenStateSection = try await read("currentState")
        guard state.version == 1, (state.record?.revision ?? 0) == cut.stateRevision,
              state.record.map({ $0.revision > 0 && Self.decodeCiphertext($0.ciphertext, limit: Self.maximumStateBytes) != nil }) ?? true else {
            throw RemoteError.invalidResponse
        }

        func readAll<Record: FrozenStorageRecord>(_ recordType: Record.Type, section: String, pageSize: Int, limit: Int) async throws -> Data {
            var records: [Record] = []
            var cursor: String?
            var position = ""
            var seen: Set<String> = []
            repeat {
                try Task.checkCancellation()
                let page: FrozenStoragePage<Record> = try await read(section, after: cursor)
                guard page.version == 1, page.records.count <= pageSize, records.count + page.records.count <= limit else {
                    throw RemoteError.invalidResponse
                }
                for record in page.records {
                    let next = record.issuerEndpointId + "/" + record.operationId
                    guard next > position, CloudflareRelayFrame.isDigest(record.issuerEndpointId),
                          CloudflareRelayFrame.isDigest(record.targetEndpointId), Self.decodeOperationID(record.operationId) != nil,
                          (1...Self.maximumWireInteger).contains(record.expiresAt),
                          record.opaquePayload.map({ Self.decodeCiphertext($0, limit: Self.maximumOperationBytes) != nil }) ?? true else {
                        throw RemoteError.invalidResponse
                    }
                    position = next
                    records.append(record)
                }
                if let next = page.next {
                    guard !next.isEmpty, next.utf8.count <= 1_024, seen.count < 512, seen.insert(next).inserted else {
                        throw RemoteError.invalidResponse
                    }
                }
                cursor = page.next
            } while cursor != nil
            guard section != "pendingOperations" || records.count == cut.pendingOperations else { throw RemoteError.invalidResponse }
            return try encoder.encode(FrozenStorageSection(records: records, version: 1))
        }
        let pending = try await readAll(FrozenPendingOperation.self, section: "pendingOperations", pageSize: 5, limit: cut.pendingOperations)
        let acknowledgments = try await readAll(FrozenAcknowledgment.self, section: "inboxAcknowledgements", pageSize: 64, limit: 32_768)
        let expectedRouting = FrozenRoutingCheckpoint(locationDigest: cut.previous, locationSequence: selected.sequence,
            membershipDigest: membership.digest, membershipSequence: membership.sequence)
        var routes: [FrozenRoutingEndpoint] = []
        var tombstones: [String] = []
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page: FrozenRoutingPage = try await read("routingProjection", after: cursor)
            let start = cursor ?? ""
            let ids = page.records.map(\.endpointId)
            let all = Set(ids).union(page.tombstones)
            guard page.version == 1, page.checkpoint == expectedRouting, all.count <= 64,
                  routes.count + tombstones.count + ids.count + page.tombstones.count <= 32_768,
                  ids == Array(Set(ids)).sorted(), page.tombstones == Array(Set(page.tombstones)).sorted(),
                  all.allSatisfy({ $0 > start && CloudflareRelayFrame.isDigest($0) }),
                  page.records.allSatisfy({ $0.valid }),
                  page.next.map({ $0 == all.max() && $0 > start }) ?? true else {
                throw RemoteError.invalidResponse
            }
            routes.append(contentsOf: page.records)
            tombstones.append(contentsOf: page.tombstones)
            cursor = page.next
        } while cursor != nil
        let routing = try encoder.encode(FrozenRoutingSection(checkpoint: expectedRouting, records: routes, tombstones: tombstones, version: 1))
        return FrozenMoveStorage(currentState: try encoder.encode(state), pendingOperations: pending,
                                 inboxAcknowledgements: acknowledgments, routingProjection: routing)
    }
    public struct CurrentState: Equatable, Sendable {
        /// A relay compare-and-set token. Authenticate the private state and its checkpoint separately.
        public let revision: Int64
        public let ciphertext: Data
    }

    public struct PendingOperation: Equatable, Sendable {
        public let operationID: Data
        public let issuerEndpointID: String
        /// The relay expiry in Unix milliseconds.
        public let expiresAt: Int64
        public let ciphertext: Data
    }

    public struct InboxCursor: Equatable, Sendable {
        fileprivate let value: String
        fileprivate let generation: String?
    }

    public struct InboxPage: Equatable, Sendable {
        public let operations: [PendingOperation]
        /// Follow this cursor even when a page contains no live operations.
        public let next: InboxCursor?
    }

    /// Fetches the account's most recent stored ciphertext. An account with no stored state returns HTTP 404.
    public func readCurrentState(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey) async throws -> CurrentState {
        let request = AccountStateReadRequest(endpointId: key.endpointID)
        let reply: AccountStateResponse = try await act(
            .stateRead, account: account, key: key, body: JSONEncoder().encode(request)
        )
        guard (1...Self.maximumWireInteger).contains(reply.revision),
              let ciphertext = Self.decodeCiphertext(reply.ciphertext, limit: Self.maximumStateBytes) else {
            throw RemoteError.invalidResponse
        }
        return CurrentState(revision: reply.revision, ciphertext: ciphertext)
    }

    /// Writes ciphertext if the relay revision matches. Use revision zero for the first write.
    public func writeCurrentState(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                  expectedRevision: Int64, ciphertext: Data) async throws -> Int64 {
        guard (0..<Self.maximumWireInteger).contains(expectedRevision) else { throw RemoteError.invalidMessage }
        try Self.validateCiphertext(ciphertext, limit: Self.maximumStateBytes)
        let request = AccountStateWriteRequest(endpointId: key.endpointID, expectedRevision: expectedRevision,
                                               ciphertext: ciphertext.base64URL)
        let reply: AccountStateWriteResponse = try await act(
            .stateWrite, account: account, key: key, body: JSONEncoder().encode(request)
        )
        guard reply.revision == expectedRevision + 1 else { throw RemoteError.invalidResponse }
        return reply.revision
    }

    /// Confirms that the relay queued the ciphertext. A retry uses the same ID, expiry and ciphertext.
    public func enqueuePendingOperation(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                        operationID: Data, targetEndpointID: String, expiresAt: Int64,
                                        ciphertext: Data) async throws {
        try await enqueueOpaquePendingOperation(account: account, key: key, operationID: operationID,
            targetEndpointID: targetEndpointID, expiresAt: expiresAt, ciphertext: ciphertext, generation: nil)
    }

    private func enqueueOpaquePendingOperation(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                               operationID: Data, targetEndpointID: String, expiresAt: Int64,
                                               ciphertext: Data, generation: String?) async throws {
        guard operationID.count == Self.operationIDBytes, CloudflareRelayFrame.isDigest(targetEndpointID),
              (1...Self.maximumWireInteger).contains(expiresAt) else {
            throw RemoteError.invalidMessage
        }
        try Self.validateCiphertext(ciphertext, limit: Self.maximumOperationBytes)
        let request = InboxEnqueueRequest(endpointId: key.endpointID, operationId: operationID.base64URL,
                                          targetEndpointId: targetEndpointID, expiresAt: expiresAt,
                                          ciphertext: ciphertext.base64URL, inboxGeneration: generation)
        let reply: InboxEnqueueResponse = try await act(
            .inboxEnqueue, account: account, key: key, body: JSONEncoder().encode(request)
        )
        guard reply.queued else { throw RemoteError.invalidResponse }
    }

    /// Queues a prepared operation for the selected recovery generation.
    public func enqueueRecoveryPendingOperation(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                                generation: RelayRecoveryInboxGeneration,
                                                submission: RelayRecoveryInboxSubmission) async throws {
        try validateRecoveryInboxGeneration(generation, account: account)
        guard submission.account == generation.account, submission.generation == generation.generation,
              submission.issuerEndpointID == key.endpointID else { throw AccountEnrollmentError.invalidCheckpoint }
        try await enqueueOpaquePendingOperation(account: account, key: key, operationID: submission.operationID,
            targetEndpointID: submission.targetEndpointID, expiresAt: submission.expiresAt,
            ciphertext: submission.frame, generation: generation.generation)
    }

    /// Start each new poll without a cursor. On a recovered account, verify each
    /// entry with the selected generation before decoding its private operation.
    public func listPendingOperations(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                      after: InboxCursor? = nil, generation: RelayRecoveryInboxGeneration? = nil) async throws -> InboxPage {
        if let generation { try validateRecoveryInboxGeneration(generation, account: account) }
        if let after, after.generation != generation?.generation { throw AccountEnrollmentError.invalidCheckpoint }
        let request = InboxListRequest(endpointId: key.endpointID, after: after?.value, inboxGeneration: generation?.generation)
        let reply: InboxListResponse = try await act(
            .inboxList, account: account, key: key, body: JSONEncoder().encode(request)
        )
        guard reply.operations.count <= Self.maximumInboxPageSize else { throw RemoteError.invalidResponse }

        var position = after?.value ?? ""
        var operations: [PendingOperation] = []
        for entry in reply.operations {
            let sortKey = entry.issuerEndpointId + "/" + entry.operationId
            guard CloudflareRelayFrame.isDigest(entry.issuerEndpointId),
                  let operationID = Self.decodeOperationID(entry.operationId), sortKey > position,
                  (1...Self.maximumWireInteger).contains(entry.expiresAt),
                  let ciphertext = Self.decodeCiphertext(entry.ciphertext, limit: Self.maximumOperationBytes) else {
                throw RemoteError.invalidResponse
            }
            position = sortKey
            operations.append(PendingOperation(operationID: operationID, issuerEndpointID: entry.issuerEndpointId,
                                               expiresAt: entry.expiresAt, ciphertext: ciphertext))
        }
        let next: InboxCursor?
        if let value = reply.next {
            let components = value.split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 2, CloudflareRelayFrame.isDigest(String(components[0])),
                  Self.decodeOperationID(String(components[1])) != nil,
                  value >= position, value > (after?.value ?? "") else {
                throw RemoteError.invalidResponse
            }
            next = InboxCursor(value: value, generation: generation?.generation)
        } else {
            next = nil
        }
        return InboxPage(operations: operations, next: next)
    }

    /// Acknowledges an exact inbox entry. The receiving server owns any durable processing receipt.
    public func acknowledgePendingOperation(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                            operationID: Data, issuerEndpointID: String,
                                            generation: RelayRecoveryInboxGeneration? = nil) async throws {
        try await acknowledgePendingOperation(account: account, key: key, operationID: operationID,
            issuerEndpointID: issuerEndpointID, generation: generation, distinguishLeaseRequired: false)
    }

    func acknowledgePendingOperation(account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey,
                                     operationID: Data, issuerEndpointID: String,
                                     generation: RelayRecoveryInboxGeneration? = nil,
                                     distinguishLeaseRequired: Bool) async throws {
        if let generation { try validateRecoveryInboxGeneration(generation, account: account) }
        guard operationID.count == Self.operationIDBytes, CloudflareRelayFrame.isDigest(issuerEndpointID) else {
            throw RemoteError.invalidMessage
        }
        let request = InboxAckRequest(endpointId: key.endpointID, operationId: operationID.base64URL,
                                      issuerEndpointId: issuerEndpointID, inboxGeneration: generation?.generation)
        let reply: InboxAckResponse = try await act(
            .inboxAck, account: account, key: key, body: JSONEncoder().encode(request),
            distinguishLeaseRequired: distinguishLeaseRequired
        )
        guard reply.acknowledged else { throw RemoteError.invalidResponse }
    }

    private func validateRecoveryInboxGeneration(_ generation: RelayRecoveryInboxGeneration, account: CloudflareRelayAccount) throws {
        guard generation.account == account.anchor, generation.relayOrigin == relay.canonicalOrigin,
              generation.relayAccountId == account.id.uuidString.lowercased() else {
            throw AccountEnrollmentError.wrongAccount
        }
    }

    private static let maximumWireInteger: Int64 = 9_007_199_254_740_991
    private static let maximumStateBytes = 48 * 1_024 - 128
    private static let maximumOperationBytes = 8 * 1_024
    private static let operationIDBytes = 16
    private static let maximumInboxPageSize = 5

    private static func validateCiphertext(_ bytes: Data, limit: Int) throws {
        guard !bytes.isEmpty else { throw RemoteError.invalidMessage }
        guard bytes.count <= limit else { throw RemoteError.messageTooLarge }
    }

    private static func decodeCiphertext(_ encoded: String, limit: Int) -> Data? {
        guard encoded.utf8.count <= (limit * 4 + 2) / 3,
              let bytes = Data(base64URL: encoded), !bytes.isEmpty, bytes.base64URL == encoded else {
            return nil
        }
        return bytes
    }

    private static func decodeOperationID(_ encoded: String) -> Data? {
        guard let bytes = decodeCiphertext(encoded, limit: operationIDBytes), bytes.count == operationIDBytes else {
            return nil
        }
        return bytes
    }
}

private struct FrozenStorageRequest: Encodable {
    let endpointId: String
    let requestId: String
    let ticketDigest: String
    let section: String
    let after: String?
}

private struct FrozenRoutingCheckpoint: Codable, Equatable {
    let locationDigest: String
    let locationSequence: Int64
    let membershipDigest: String
    let membershipSequence: Int64
}

private struct FrozenRoutingEndpoint: Codable {
    let endpointId: String
    let kind: String
    let relayEnabled: Bool
    let revision: Int64
    let signingKey: String

    var valid: Bool {
        guard kind == "client" || kind == "server", (0...9_007_199_254_740_991).contains(revision),
              let key = Data(base64URL: signingKey), key.count == 32, key.base64URL == signingKey else { return false }
        return SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined() == endpointId
    }
}

private struct FrozenRoutingPage: Decodable {
    let checkpoint: FrozenRoutingCheckpoint
    let records: [FrozenRoutingEndpoint]
    let tombstones: [String]
    let version: Int
    let next: String?
}

private struct FrozenRoutingSection: Encodable {
    let checkpoint: FrozenRoutingCheckpoint
    let records: [FrozenRoutingEndpoint]
    let tombstones: [String]
    let version: Int
}

private struct FrozenStateSection: Codable {
    struct Record: Codable {
        let ciphertext: String
        let revision: Int64
    }

    private enum CodingKeys: String, CodingKey { case record, version }
    let record: Record?
    let version: Int

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(record, forKey: .record)
        try container.encode(version, forKey: .version)
    }
}

private protocol FrozenStorageRecord: Codable {
    var expiresAt: Int64 { get }
    var issuerEndpointId: String { get }
    var operationId: String { get }
    var targetEndpointId: String { get }
    var opaquePayload: String? { get }
}

private struct FrozenPendingOperation: FrozenStorageRecord {
    let ciphertext: String
    let expiresAt: Int64
    let issuerEndpointId: String
    let operationId: String
    let targetEndpointId: String

    var opaquePayload: String? { ciphertext }
}

private struct FrozenAcknowledgment: FrozenStorageRecord {
    let expiresAt: Int64
    let issuerEndpointId: String
    let operationId: String
    let targetEndpointId: String

    var opaquePayload: String? { nil }
}

private struct FrozenStoragePage<Record: Decodable>: Decodable {
    let records: [Record]
    let version: Int
    let next: String?
}

private struct FrozenStorageSection<Record: Encodable>: Encodable {
    let records: [Record]
    let version: Int
}

private struct AccountStateReadRequest: Encodable {
    let endpointId: String
}

private struct AccountStateWriteRequest: Encodable {
    let endpointId: String
    let expectedRevision: Int64
    let ciphertext: String
}

private struct AccountStateResponse: Decodable {
    let revision: Int64
    let ciphertext: String
}

private struct AccountStateWriteResponse: Decodable {
    let revision: Int64
}

private struct InboxEnqueueRequest: Encodable {
    let endpointId: String
    let operationId: String
    let targetEndpointId: String
    let expiresAt: Int64
    let ciphertext: String
    let inboxGeneration: String?
}

private struct InboxEnqueueResponse: Decodable {
    let queued: Bool
}

private struct InboxListRequest: Encodable {
    let endpointId: String
    let after: String?
    let inboxGeneration: String?
}

private struct InboxListResponse: Decodable {
    let operations: [Entry]
    let next: String?

    struct Entry: Decodable {
        let operationId: String
        let issuerEndpointId: String
        let expiresAt: Int64
        let ciphertext: String
    }

    private enum CodingKeys: String, CodingKey { case operations, next }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        operations = try values.decode([Entry].self, forKey: .operations)
        next = try values.decode(String?.self, forKey: .next)
    }
}

private struct InboxAckRequest: Encodable {
    let endpointId: String
    let operationId: String
    let issuerEndpointId: String
    let inboxGeneration: String?
}

private struct InboxAckResponse: Decodable {
    let acknowledged: Bool
}
