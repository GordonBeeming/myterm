import Foundation
import NIOCore
import os

/// The native session-owner protocol over an authority-verified relay route.
public struct CloudflareRelayTerminal: Sendable {
    private let client: CloudflareRelayClient
    private let account: CloudflareRelayAccount
    private let localKey: CloudflareRelayEndpointKey
    private let membership: EnrollmentMembershipStore
    private let serverEndpoint: String

    public init(client: CloudflareRelayClient, account: CloudflareRelayAccount,
                localKey: CloudflareRelayEndpointKey, membership: EnrollmentMembershipStore,
                serverEndpointID: String) throws {
        guard CloudflareRelayFrame.isDigest(serverEndpointID), serverEndpointID != localKey.endpointID else {
            throw RemoteError.wrongPeer
        }
        self.client = client
        self.account = account
        self.localKey = localKey
        self.membership = membership
        self.serverEndpoint = serverEndpointID
    }

    public func matches(origin: String, accountID: UUID) -> Bool {
        client.relay.canonicalOrigin == origin && account.id == accountID
    }

    public func matches(origin: String, accountID: UUID, serverEndpointID: String) -> Bool {
        matches(origin: origin, accountID: accountID) && serverEndpoint == serverEndpointID
    }

    public static func isRecoverableTransportFailure(_ error: any Error) -> Bool {
        RelayTerminalTLS.isTransportClose(error)
    }

    public func withConnection<Output: Sendable>(
        _ use: @escaping @Sendable (RelayTerminalByteChannel) async throws -> Output
    ) async throws -> Output {
        try await withConnection(receiveOwnerEvents: false, use)
    }

    private func withConnection<Output: Sendable>(
        receiveOwnerEvents: Bool,
        _ use: @escaping @Sendable (RelayTerminalByteChannel) async throws -> Output
    ) async throws -> Output {
        let scope = RelayEndpointSocketLease.Scope(client: client, account: account, key: localKey)
        let token = try RelayEndpointSocketLease.beginNative(scope)
        defer { RelayEndpointSocketLease.endNative(scope, token: token) }
        return try await runConnection(nativeToken: token, receiveOwnerEvents: receiveOwnerEvents, use)
    }

    public func withOwner<Output: Sendable>(
        _ use: @escaping @Sendable (NativeRelayTerminalOwner) async throws -> Output
    ) async throws -> Output {
        let clientID = try CloudflareCompanionTransport.connectionID(for: localKey.endpointID)
        return try await withConnection(receiveOwnerEvents: true) { channel in
            try await use(NativeRelayTerminalOwner(channel: channel, clientID: clientID))
        }
    }

    /// The raw owner stream, for a caller that shares it between consumers.
    public var serverOpener: RelayServerOpener {
        { use in
            try await withConnection(receiveOwnerEvents: true) { channel in try await use(channel) }
        }
    }

    /// The identity the server's terminal owner knows this device by.
    public func terminalClientID() throws -> UUID {
        try CloudflareCompanionTransport.connectionID(for: localKey.endpointID)
    }

    private func runConnection<Output: Sendable>(
        nativeToken: UUID,
        receiveOwnerEvents: Bool,
        _ use: @escaping @Sendable (RelayTerminalByteChannel) async throws -> Output
    ) async throws -> Output {
        let serverKey = try await authorizedServerKey()
        let socket = CloudflareRelaySocket(client: client, account: account, key: localKey, nativeToken: nativeToken)
        return try await withTaskCancellationHandler {
            do {
                let events = try await socket.connect()
                let result = try await RelayTerminalTLS.withConnection(
                    clientKey: localKey, pinnedServerKey: serverKey, receiveOwnerEvents: receiveOwnerEvents,
                    carry: { wire in
                        try await carry(wire, events: events, socket: socket, generation: nativeToken,
                                        receiveOwnerEvents: receiveOwnerEvents)
                    },
                    use: use
                )
                await socket.disconnect()
                return result
            } catch {
                await socket.disconnect()
                throw error
            }
        } onCancel: {
            Task { await socket.disconnect() }
        }
    }

    private func authorizedServerKey() async throws -> Data {
        for server in try await membership.servers() where server.membership == .canonical {
            if server.request.account == account.anchor, try server.request.server.id == serverEndpoint {
                return try server.request.server.publicKey().rawRepresentation
            }
        }
        throw RemoteError.wrongPeer
    }

    private func carry(_ wire: RelayTerminalTLS.Ciphertext,
                       events: AsyncThrowingStream<CloudflareRelayEvent, Error>,
                       socket: CloudflareRelaySocket, generation: UUID,
                       receiveOwnerEvents: Bool) async throws {
        let carrier = NativeRelayCarrier(generation: generation)
        let (oneReady, announceReady) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                var ready = false
                var canAcknowledge = true
                defer { announceReady.finish() }
                for try await event in events {
                    switch event {
                    case .ready:
                        guard !ready else { throw RemoteError.invalidMessage }
                        ready = true
                        announceReady.yield(())
                        announceReady.finish()
                    case .frame(let frame):
                        guard ready else { throw RemoteError.invalidMessage }
                        if frame.sender == serverEndpoint, let ciphertext = carrier.serverCiphertext(frame.ciphertext) {
                            try await wire.output.write(ByteBuffer(bytes: ciphertext))
                        }
                        if canAcknowledge {
                            do { try await socket.acknowledge(frame.receipt) }
                            catch where receiveOwnerEvents && RelayTerminalTLS.isTransportClose(error) {
                                // The socket has closed, but its event stream can still contain accepted ciphertext.
                                canAcknowledge = false
                            }
                        }
                    case .unavailable(let endpoint):
                        if endpoint == serverEndpoint { throw RemoteError.disconnected }
                    }
                }
                return true
            }
            group.addTask {
                var iterator = oneReady.makeAsyncIterator()
                guard await iterator.next() != nil else { throw RemoteError.disconnected }
                var starts = true
                for try await buffer in wire.input {
                    let bytes = Data(buffer.readableBytesView)
                    for start in stride(from: 0, to: bytes.count, by: RelayTerminalTLS.maximumRecord) {
                        let chunk = Data(bytes.dropFirst(start).prefix(RelayTerminalTLS.maximumRecord))
                        do {
                            try await socket.send(destination: serverEndpoint, ciphertext: carrier.frame(chunk, starts: starts))
                        } catch where receiveOwnerEvents && RelayTerminalTLS.isTransportClose(error) {
                            return false
                        }
                        starts = false
                    }
                }
                return !receiveOwnerEvents
            }
            defer { group.cancelAll() }
            while let ended = try await group.next() {
                if ended { return }
            }
        }
    }
}

struct NativeRelayCarrier: Sendable {
    private let generation: Data
    private static let headerSize = 17

    init(generation: UUID) {
        self.generation = withUnsafeBytes(of: generation.uuid) { Data($0) }
    }

    func frame(_ ciphertext: Data, starts: Bool) -> Data {
        Data([starts ? 1 : 0]) + generation + ciphertext
    }

    /// A frame numbered so that the server keeps them in order, for sending several at once.
    func frame(_ ciphertext: Data, sequence: UInt32) -> Data {
        var big = sequence.bigEndian
        return Data([2]) + generation + withUnsafeBytes(of: &big) { Data($0) } + ciphertext
    }

    func serverCiphertext(_ frame: Data) -> Data? {
        let size = frame.count - Self.headerSize
        guard (1...RelayTerminalTLS.maximumRecord).contains(size), frame.first == 0,
              frame.dropFirst().prefix(generation.count) == generation else { return nil }
        return frame.dropFirst(Self.headerSize)
    }
}

enum RelayEndpointSocketLease {
    struct Scope: Hashable, Sendable {
        let origin: String
        let account: UUID
        let endpoint: String

        init(client: CloudflareRelayClient, account: CloudflareRelayAccount,
             key: CloudflareRelayEndpointKey) {
            origin = client.relay.canonicalOrigin
            self.account = account.id
            endpoint = key.endpointID
        }
    }

    private struct State: Sendable {
        var native: [Scope: UUID] = [:]
        var legacy: [Scope: Set<UUID>] = [:]
    }

    private static let ownership = OSAllocatedUnfairLock(initialState: State())

    static func beginNative(_ scope: Scope) throws -> UUID {
        try ownership.withLock { state in
            guard state.native[scope] == nil, state.legacy[scope] == nil else {
                throw RemoteError.connectionInUse
            }
            let token = UUID()
            state.native[scope] = token
            return token
        }
    }

    static func requiresNative(_ scope: Scope, token: UUID) throws {
        guard ownership.withLock({ $0.native[scope] == token }) else { throw RemoteError.disconnected }
    }

    static func endNative(_ scope: Scope, token: UUID) {
        ownership.withLock { state in
            if state.native[scope] == token { state.native[scope] = nil }
        }
    }

    static func beginLegacy(_ scope: Scope) throws -> UUID {
        try ownership.withLock { state in
            guard state.native[scope] == nil else { throw RemoteError.connectionInUse }
            let token = UUID()
            state.legacy[scope, default: []].insert(token)
            return token
        }
    }

    static func endLegacy(_ scope: Scope, token: UUID) {
        ownership.withLock { state in
            state.legacy[scope]?.remove(token)
            if state.legacy[scope]?.isEmpty == true { state.legacy[scope] = nil }
        }
    }
}
