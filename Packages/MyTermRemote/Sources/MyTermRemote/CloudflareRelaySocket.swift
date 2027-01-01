import CoreFoundation
import Foundation
#if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
import os
#endif

public enum CloudflareRelayEvent: Equatable, Sendable {
    case ready
    case unavailable(endpointID: String)
    case frame(CloudflareRelayFrame.Incoming)
}

/// Keeps the relay's TLS socket and signed liveness separate from application encryption.
public actor CloudflareRelaySocket {
    private enum DeliveryReply: Sendable { case queued, deferred, unavailable }
    private struct PeerUnavailable: Error {}

    /// The relay sends a liveness challenge every 30 seconds and forgets a socket that has not
    /// answered for 120. Three missed challenges mean this end is talking to nobody, which TCP alone
    /// never reports to a side that only listens.
    static let silenceLimit = Duration.seconds(90)

    #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
    /// Lets a development build open the socket against a relay on this computer.
    public static let testSocketTask =
        OSAllocatedUnfairLock<(@Sendable (URLRequest) -> URLSessionWebSocketTask)?>(initialState: nil)
    #endif

    private let client: CloudflareRelayClient
    private let account: CloudflareRelayAccount
    private let key: CloudflareRelayEndpointKey
    private let session: URLSession
    private let leaseScope: RelayEndpointSocketLease.Scope
    private let nativeToken: UUID?
    private let silenceLimit: Duration
    private var legacyToken: UUID?

    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var silenceWatch: Task<Void, Never>?
    /// Counts time asleep, so a socket that died while the device slept is dropped on waking.
    private var lastReceived = ContinuousClock.now
    private var continuation: AsyncThrowingStream<CloudflareRelayEvent, Error>.Continuation?
    private var ready = false
    private var generation = UUID()
    private var opening = false
    private var receipts: [String] = []
    private var writer: Task<Void, Error>?
    private var pendingWrites = 0
    /// One frame at a time per destination: a reply names only the destination, and a server that
    /// is slow to take frames must not hold up the frames for another.
    ///
    /// Who is waiting to send to a destination. An entry means one frame is on its way to it.
    private struct Turns {
        var urgent: [CheckedContinuation<Void, Error>] = []
        var others: [CheckedContinuation<Void, Error>] = []
    }
    /// A health record or a keystroke. Those go ahead of bulk output waiting for the same server,
    /// which closes a connection it has not heard from in five seconds.
    private static let urgentBytes = 128
    private var turns: [String: Turns] = [:]
    private var pendingDeliveries = 0
    /// The frames on their way to one destination that the relay has yet to answer.
    private struct Delivery {
        let replies: AsyncStream<DeliveryReply>.Continuation
        var unanswered: Int
    }
    private var deliveries: [String: Delivery] = [:]
    /// Longer than one frame's five seconds: a slow link has many to carry.
    private static let batchPatience = Duration.seconds(30)

    public init(client: CloudflareRelayClient, account: CloudflareRelayAccount, key: CloudflareRelayEndpointKey) {
        self.init(client: client, account: account, key: key, nativeToken: nil)
    }

    init(client: CloudflareRelayClient, account: CloudflareRelayAccount,
         key: CloudflareRelayEndpointKey, nativeToken: UUID?,
         silenceLimit: Duration = CloudflareRelaySocket.silenceLimit) {
        self.nativeToken = nativeToken
        self.silenceLimit = silenceLimit
        leaseScope = RelayEndpointSocketLease.Scope(client: client, account: account, key: key)
        self.client = client
        self.account = account
        self.key = key
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: CloudflareRelayNoRedirect(), delegateQueue: nil)
    }

    deinit {
        if let legacyToken { RelayEndpointSocketLease.endLegacy(leaseScope, token: legacyToken) }
        reader?.cancel()
        silenceWatch?.cancel()
        writer?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        continuation?.finish()
        session.invalidateAndCancel()
    }

    public func connect() async throws -> AsyncThrowingStream<CloudflareRelayEvent, Error> {
        guard socket == nil, !opening else { throw RemoteError.invalidMessage }
        if let nativeToken {
            try RelayEndpointSocketLease.requiresNative(leaseScope, token: nativeToken)
        } else {
            legacyToken = try RelayEndpointSocketLease.beginLegacy(leaseScope)
        }
        opening = true
        let attempt = UUID()
        generation = attempt
        defer {
            if generation == attempt {
                opening = false
                if socket == nil { releaseLegacyLease() }
            }
        }

        let ticket = try await client.connectTicket(account: account, key: key)
        try Task.checkCancellation()
        guard generation == attempt else { throw RemoteError.disconnected }
        let path = "v1/accounts/\(account.id.uuidString.lowercased())/socket"
        var components = URLComponents(url: client.relay.appending(path: path), resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        components?.queryItems = [URLQueryItem(name: "flow", value: "1")]
        guard let url = components?.url, client.relay.hasSameSecureAuthority(as: url) else {
            throw RemoteError.invalidEndpoint
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(ticket.ticket)", forHTTPHeaderField: "Authorization")
        return listen(on: openTask(request), attempt: attempt)
    }

    private func openTask(_ request: URLRequest) -> URLSessionWebSocketTask {
        #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
        if let make = Self.testSocketTask.withLock({ $0 }) {
            let task = make(request)
            task.maximumMessageSize = Self.maximumMessageSize
            return task
        }
        #endif
        return Self.makeWebSocketTask(session: session, request: request)
    }

    /// Starts reading a socket for the attempt that owns it.
    func listen(on task: URLSessionWebSocketTask,
                attempt: UUID) -> AsyncThrowingStream<CloudflareRelayEvent, Error> {
        generation = attempt
        socket = task
        let (stream, continuation) = AsyncThrowingStream<CloudflareRelayEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(24)
        )
        self.continuation = continuation
        continuation.onTermination = { @Sendable [weak self] _ in
            Task { await self?.endIfCurrent(attempt) }
        }
        task.resume()
        reader = Task { [weak self] in await self?.read(task, attempt: attempt) }
        lastReceived = .now
        silenceWatch = Task { [weak self] in
            while let deadline = await self?.silenceDeadline(attempt) {
                do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                await self?.endIfSilent(attempt)
            }
        }
        return stream
    }

    private func silenceDeadline(_ attempt: UUID) -> ContinuousClock.Instant? {
        generation == attempt ? lastReceived.advanced(by: silenceLimit) : nil
    }

    private func endIfSilent(_ attempt: UUID) {
        guard generation == attempt, lastReceived.advanced(by: silenceLimit) <= .now else { return }
        end(failure: RemoteError.timedOut)
    }

    private static let maximumMessageSize = 128 * 1_024

    static func makeWebSocketTask(session: URLSession, request: URLRequest) -> URLSessionWebSocketTask {
        let task = session.webSocketTask(with: request)
        // URLSession can apply this limit before decompression. Encrypted frames can grow
        // under permessage-deflate, so leave headroom and validate the decoded frame separately.
        task.maximumMessageSize = maximumMessageSize
        return task
    }

    public func send(destination: String, ciphertext: Data) async throws {
        try await send(destination: destination, ciphertexts: [ciphertext])
    }

    /// Puts several frames on their way at once. When the relay defers any, all of them are sent
    /// again, so the receiver has to be one that drops what it already has and what is out of order.
    public func send(destination: String, ciphertexts: [Data]) async throws {
        guard let socket, ready else { throw RemoteError.disconnected }
        guard pendingDeliveries < 128, !ciphertexts.isEmpty, ciphertexts.count <= 16 else {
            throw RemoteError.messageTooLarge
        }
        let payloads = try ciphertexts.map {
            try CloudflareRelayFrame.outgoing(destination: destination, ciphertext: $0)
        }
        let attempt = generation
        pendingDeliveries += 1
        defer { if attempt == generation { pendingDeliveries -= 1 } }
        let urgent = ciphertexts.count == 1 && ciphertexts[0].count <= Self.urgentBytes
        try await takeTurn(destination, urgent: urgent)
        defer { if attempt == generation { endTurn(destination) } }
        // Not cancelled with its caller: a frame half delivered leaves the flow control unsure.
        let delivery = Task { [weak self] in
            guard let self else { throw RemoteError.disconnected }
            try await self.deliver(payloads, destination: destination, urgent: urgent,
                                   socket: socket, attempt: attempt)
        }
        do { try await delivery.value }
        catch is PeerUnavailable { throw RemoteError.disconnected }
        catch {
            if attempt == generation { end(failure: error) }
            throw error
        }
    }

    /// - Parameter first: for a frame that had its turn already and goes before the others waiting.
    private func takeTurn(_ destination: String, urgent: Bool, first: Bool = false) async throws {
        guard turns[destination] != nil else {
            turns[destination] = Turns()
            return
        }
        try await withCheckedThrowingContinuation { turn in
            if urgent { turns[destination]?.urgent.append(turn) }
            else if first { turns[destination]?.others.insert(turn, at: 0) }
            else { turns[destination]?.others.append(turn) }
        }
    }

    private func endTurn(_ destination: String) {
        guard var waiting = turns[destination] else { return }
        let next: CheckedContinuation<Void, Error>
        if !waiting.urgent.isEmpty {
            next = waiting.urgent.removeFirst()
        } else if !waiting.others.isEmpty {
            next = waiting.others.removeFirst()
        } else {
            turns[destination] = nil
            return
        }
        turns[destination] = waiting
        next.resume()
    }

    /// A deferred frame never entered the receiver's queue. Only that frame can be retried.
    private func deliver(_ payloads: [Data], destination: String, urgent: Bool,
                         socket: URLSessionWebSocketTask, attempt: UUID) async throws {
        let deadline = ContinuousClock.now.advanced(
            by: payloads.count == 1 ? .seconds(5) : Self.batchPatience)
        while ContinuousClock.now < deadline {
            switch try await offer(payloads, destination: destination, deadline: deadline,
                                   socket: socket, attempt: attempt) {
            case .queued: return
            case .unavailable: throw PeerUnavailable()
            case .deferred:
                try await Task.sleep(for: .milliseconds(100))
                // A small frame often fits where a large one was refused, and the server's five
                // seconds of patience are running while this one is retried.
                if !urgent, attempt == generation, turns[destination]?.urgent.isEmpty == false {
                    endTurn(destination)
                    try await takeTurn(destination, urgent: false, first: true)
                }
            }
        }
        // Every attempt was answered, so the socket is fine; only this destination is not taking frames.
        throw PeerUnavailable()
    }

    /// Sends the frames once and waits for what the relay says of each.
    private func offer(_ payloads: [Data], destination: String, deadline: ContinuousClock.Instant,
                       socket: URLSessionWebSocketTask, attempt: UUID) async throws -> DeliveryReply {
        try Task.checkCancellation()
        guard attempt == generation else { throw RemoteError.disconnected }
        let (replies, reply) = AsyncStream<DeliveryReply>.makeStream()
        deliveries[destination] = Delivery(replies: reply, unanswered: payloads.count)
        defer {
            reply.finish()
            if attempt == generation { deliveries[destination] = nil }
        }
        for payload in payloads { try await write(.data(payload), to: socket) }
        let count = payloads.count
        return try await withThrowingTaskGroup(of: DeliveryReply.self) { group in
            group.addTask {
                var answered = 0
                var worst = DeliveryReply.queued
                for await value in replies {
                    if value == .unavailable || (value == .deferred && worst == .queued) { worst = value }
                    answered += 1
                    if answered == count { return worst }
                }
                throw RemoteError.disconnected
            }
            group.addTask {
                try await ContinuousClock().sleep(until: deadline)
                throw RemoteError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw RemoteError.disconnected }
            return result
        }
    }

    /// Call only once the application has authenticated and accepted the encrypted frame.
    public func acknowledge(_ receipt: String) async throws {
        guard let socket, ready else { throw RemoteError.disconnected }
        guard receipts.first == receipt else { throw RemoteError.invalidMessage }
        guard pendingWrites < 32 else { throw RemoteError.messageTooLarge }
        receipts.removeFirst()
        try await write(.string(try Self.text(["ack": receipt])), to: socket)
    }

    public func disconnect() { end() }

    public func ping() async throws {
        guard let socket, ready else { throw RemoteError.disconnected }
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            socket.sendPing { error in
                if let error { completion.resume(throwing: error) }
                else { completion.resume() }
            }
        }
    }

    private func endIfCurrent(_ attempt: UUID) {
        if generation == attempt { end() }
    }

    private func read(_ task: URLSessionWebSocketTask, attempt: UUID) async {
        do {
            while !Task.isCancelled, generation == attempt {
                let message = try await task.receive()
                guard generation == attempt else { return }
                lastReceived = .now
                switch message {
                case .string(let text):
                    try await handleControl(text, socket: task)
                case .data(let data):
                    guard ready, receipts.count < 24 else { throw RemoteError.invalidMessage }
                    let frame = try CloudflareRelayFrame.received(data)
                    receipts.append(frame.receipt)
                    try yield(.frame(frame))
                @unknown default: throw RemoteError.invalidMessage
                }
            }
        } catch {
            if generation == attempt { end(failure: error) }
        }
    }

    private func handleControl(_ text: String, socket: URLSessionWebSocketTask) async throws {
        let control = try CloudflareRelayControl(text: text)
        switch control {
        case .liveness(let nonce):
            let proof = try key.proof(for: client.relay, anchor: account.anchor, purpose: .liveness, nonce: nonce)
            try await write(.string(try Self.text(["nonce": nonce, "proof": proof])), to: socket)
        case .ready:
            guard !ready else { throw RemoteError.invalidMessage }
            ready = true
            try yield(.ready)
        case .unavailable(let id):
            guard ready else { throw RemoteError.invalidMessage }
            if deliveries[id] != nil { try completeDelivery(to: id, result: .unavailable) }
            try yield(.unavailable(endpointID: id))
        case .queued(let id):
            try completeDelivery(to: id, result: .queued)
        case .deferred(let id):
            try completeDelivery(to: id, result: .deferred)
        }
    }

    private func completeDelivery(to destination: String, result: DeliveryReply) throws {
        guard ready, var delivery = deliveries[destination],
              case .enqueued = delivery.replies.yield(result) else { throw RemoteError.invalidMessage }
        delivery.unanswered -= 1
        deliveries[destination] = delivery.unanswered == 0 ? nil : delivery
    }

    private func yield(_ event: CloudflareRelayEvent) throws {
        guard case .enqueued = continuation?.yield(event) else { throw RemoteError.disconnected }
    }

    private func write(_ message: URLSessionWebSocketTask.Message, to socket: URLSessionWebSocketTask) async throws {
        guard pendingWrites < 32 else { throw RemoteError.messageTooLarge }
        let attempt = generation
        let previous = writer
        let operation = Task {
            if let previous { try await previous.value }
            try Task.checkCancellation()
            try await socket.send(message)
        }
        writer = operation
        pendingWrites += 1
        defer { if attempt == generation { pendingWrites -= 1 } }
        do { try await operation.value }
        catch {
            if attempt == generation { end(failure: error) }
            throw error
        }
    }

    private func end(failure: Error? = nil) {
        generation = UUID()
        opening = false
        ready = false
        receipts.removeAll()
        pendingWrites = 0
        for delivery in deliveries.values { delivery.replies.finish() }
        deliveries.removeAll()
        pendingDeliveries = 0
        let waiting = turns.values.flatMap { $0.urgent + $0.others }
        turns.removeAll()
        for turn in waiting { turn.resume(throwing: RemoteError.disconnected) }
        reader?.cancel()
        reader = nil
        silenceWatch?.cancel()
        silenceWatch = nil
        writer?.cancel()
        writer = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        releaseLegacyLease()
        continuation?.finish(throwing: failure)
        continuation = nil
    }

    private func releaseLegacyLease() {
        if let legacyToken { RelayEndpointSocketLease.endLegacy(leaseScope, token: legacyToken) }
        legacyToken = nil
    }

    private static func text(_ body: [String: String]) throws -> String {
        String(decoding: try JSONEncoder().encode(body), as: UTF8.self)
    }
}

enum CloudflareRelayControl: Equatable {
    case liveness(nonce: String)
    case ready
    case unavailable(String)
    case queued(String)
    case deferred(String)

    init(text: String) throws {
        guard text.utf8.count <= 512,
              let body = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw RemoteError.invalidMessage
        }
        if body.count == 2, body["challenge"] as? String == "liveness",
           let nonce = body["nonce"] as? String,
           let decoded = Data(base64URL: nonce), decoded.count == 32, decoded.base64URL == nonce {
            self = .liveness(nonce: nonce)
        } else if body.count == 1, let value = body["ready"] as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID(), value.boolValue {
            self = .ready
        } else if body.count == 1, let endpoint = body["unavailable"] as? String,
                  CloudflareRelayFrame.isDigest(endpoint) {
            self = .unavailable(endpoint)
        } else if body.count == 1, let endpoint = body["queued"] as? String,
                  CloudflareRelayFrame.isDigest(endpoint) {
            self = .queued(endpoint)
        } else if body.count == 1, let endpoint = body["deferred"] as? String,
                  CloudflareRelayFrame.isDigest(endpoint) {
            self = .deferred(endpoint)
        } else {
            throw RemoteError.invalidMessage
        }
    }
}
