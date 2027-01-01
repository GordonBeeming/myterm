import CryptoKit
import Foundation
import NIOCore
import os

/// A connection carrying the MyTerm server protocol: a relay lane, or a local socket.
public protocol AccountByteStream: RelayServerByteStream {
    func close() async
}

/// Opens one new connection to a server each time it is called.
public typealias AccountStreamOpener = @Sendable () async throws -> any AccountByteStream

/// The websocket operations the connection needs, so lanes can be tested without a relay.
protocol AccountRelaySocket: Sendable {
    func connect() async throws -> AsyncThrowingStream<CloudflareRelayEvent, Error>
    func send(destination: String, ciphertext: Data) async throws
    func send(destination: String, ciphertexts: [Data]) async throws
    func acknowledge(_ receipt: String) async throws
    func disconnect() async
}

extension AccountRelaySocket {
    /// One at a time, for a socket with no faster way.
    func send(destination: String, ciphertexts: [Data]) async throws {
        for ciphertext in ciphertexts { try await send(destination: destination, ciphertext: ciphertext) }
    }
}

extension CloudflareRelaySocket: AccountRelaySocket {}

/// This device's one websocket for an account, shared by every lane to every server.
public actor AccountRelayConnection {
    public enum State: Equatable, Sendable {
        case idle
        case connecting
        case connected
        /// Retrying.
        case offline(String)
        case signedOut
    }

    /// The server closes a lane after five silent seconds. Every lane to a server shares one
    /// delivery queue, so records go no more often than that needs.
    private static let heartbeatInterval = Duration.seconds(2)
    private static let recordBuffer = 1_024
    /// The start flag and the lane's generation.
    private static let carrierHeader = 17
    /// How long closing waits for the server's own closing alert.
    private static let closingLimit = Duration.seconds(1)
    private static let inboundLimit = 8 * 1_024 * 1_024
    /// The server's cap on one device's lanes.
    static let lanesPerServer = 16
    /// Lanes that stay open leave this many for requests, which finish and give theirs back.
    static let lanesKeptForRequests = 4

    enum LaneUse: Sendable {
        /// One exchange, then closed.
        case request
        /// A terminal, tunnel, conversation or watcher, open for as long as someone wants it.
        case session
    }

    private struct Lane {
        let serverID: String
        let use: LaneUse
        let carrier: NativeRelayCarrier
        let inbox: LaneInbox
    }

    private let endpointKey: CloudflareRelayEndpointKey
    private let makeSocket: @Sendable () throws -> (socket: any AccountRelaySocket, release: @Sendable () -> Void)
    private let reconnectDelay: @Sendable (Int) -> Duration
    private let readyTimeout: Duration
    /// nil until the caller or the first lane says.
    private var active: Bool?
    private var runner: Task<Void, Never>?
    private var runID = UUID()
    private var socket: (any AccountRelaySocket)?
    private var lanes: [Data: Lane] = [:]
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var slotWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private nonisolated let budgets = OSAllocatedUnfairLock(initialState: [String: AccountLaneBudgets]())
    private var stateContinuations: [UUID: AsyncStream<State>.Continuation] = [:]

    public private(set) var state: State = .idle

    public init(account: CloudflareRelayAccount, endpointKey: CloudflareRelayEndpointKey,
                relay: CloudflareRelayClient) {
        self.init(endpointKey: endpointKey, makeSocket: {
            // The relay allows a device one socket, so the other users of it in this process are refused.
            let scope = RelayEndpointSocketLease.Scope(client: relay, account: account, key: endpointKey)
            let token = try RelayEndpointSocketLease.beginNative(scope)
            let socket = CloudflareRelaySocket(client: relay, account: account, key: endpointKey,
                                               nativeToken: token)
            return (socket, { RelayEndpointSocketLease.endNative(scope, token: token) })
        })
    }

    init(endpointKey: CloudflareRelayEndpointKey,
         makeSocket: @escaping @Sendable () throws -> (socket: any AccountRelaySocket, release: @Sendable () -> Void),
         reconnectDelay: @escaping @Sendable (Int) -> Duration = { .seconds(min(1 << min($0, 5), 30)) },
         readyTimeout: Duration = .seconds(20)) {
        self.endpointKey = endpointKey
        self.makeSocket = makeSocket
        self.reconnectDelay = reconnectDelay
        self.readyTimeout = readyTimeout
    }

    deinit {
        runner?.cancel()
        for continuation in stateContinuations.values { continuation.finish() }
    }

    public var states: AsyncStream<State> {
        let (stream, continuation) = AsyncStream<State>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        stateContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.forget(id) } }
        continuation.yield(state)
        return stream
    }

    private func forget(_ id: UUID) { stateContinuations[id] = nil }

    /// While active a dropped socket is reconnected without limit.
    public func setActive(_ active: Bool) async {
        self.active = active
        if active {
            start()
        } else {
            await stop(.idle)
        }
    }

    public func close() async { await setActive(false) }

    nonisolated func budgets(for serverID: String) -> AccountLaneBudgets {
        budgets.withLock { held in
            if let existing = held[serverID] { return existing }
            let made = AccountLaneBudgets()
            held[serverID] = made
            return made
        }
    }

    /// Opens a lane, connecting the socket first unless the connection has been made inactive.
    public func openLane(to server: AccountLayout.Server) async throws -> RelayLane {
        try await openLane(to: server, use: .session, slotWait: readyTimeout)
    }

    /// Waits up to `slotWait` for one of the server's lanes, then fails with `tooManyConnections`.
    func openLane(to server: AccountLayout.Server, use: LaneUse, slotWait: Duration) async throws -> RelayLane {
        guard let pinned = Data(base64URL: server.signingKey), pinned.count == 32,
              SHA256.hash(data: pinned).map({ String(format: "%02x", $0) }).joined() == server.id else {
            throw AccountError.invalidServerKey
        }
        let deadline = ContinuousClock.now.advanced(by: slotWait)
        // Nothing is awaited between finding room and taking it.
        while true {
            try await connected()
            if hasRoom(server.id, use) { break }
            try await slotFreed(before: deadline)
        }
        let generation = UUID()
        let carrier = NativeRelayCarrier(generation: generation)
        let routeKey = withUnsafeBytes(of: generation.uuid) { Data($0) }
        let inbox = LaneInbox(limit: Self.inboundLimit)
        lanes[routeKey] = Lane(serverID: server.id, use: use, carrier: carrier, inbox: inbox)

        let (opened, open) = AsyncThrowingStream<RelayTerminalByteChannel, Error>.makeStream()
        let key = endpointKey
        let forward: @Sendable ([Data]) async throws -> Void = { [weak self] frames in
            guard let self else { throw RemoteError.disconnected }
            try await self.send(frames, to: server.id, lane: routeKey)
        }
        let discard: @Sendable () async -> Void = { [weak self] in await self?.remove(routeKey) }
        let session = Task {
            var reason: String?
            do {
                try await RelayTerminalTLS.withConnection(
                    clientKey: key, pinnedServerKey: pinned, receiveOwnerEvents: true,
                    heartbeatInterval: Self.heartbeatInterval, recordBuffer: Self.recordBuffer,
                    carry: { wire in
                        try await Self.carry(wire, inbox: inbox, carrier: carrier, send: forward)
                    },
                    use: { channel in
                        open.yield(channel)
                        open.finish()
                        await inbox.closed()
                    })
                reason = inbox.reason
                open.finish(throwing: RemoteError.disconnected)
            } catch {
                reason = inbox.reason ?? error.localizedDescription
                open.finish(throwing: inbox.failure ?? error)
            }
            inbox.finish(RemoteError.disconnected)
            await discard()
            return reason
        }

        // A server that never answers the handshake must not hold the caller, or the lane.
        let timeout = readyTimeout
        let watchdog = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            open.finish(throwing: RemoteError.timedOut)
            inbox.finish(RemoteError.timedOut)
            session.cancel()
            await self?.remove(routeKey)
        }
        defer { watchdog.cancel() }
        do {
            var iterator = opened.makeAsyncIterator()
            guard let channel = try await iterator.next() else { throw RemoteError.disconnected }
            try Task.checkCancellation()
            return RelayLane(
                server: server, incoming: channel.incoming, pipeline: { inbox.pipeline() },
                send: { bytes in
                    guard !inbox.isFinished else { throw RemoteError.disconnected }
                    try await channel.send(bytes)
                },
                close: {
                    // Frames handed over just before closing are still on their way to the socket.
                    if !inbox.isFinished {
                        do { try await Task.sleep(for: .milliseconds(100)) } catch {}
                        // The server frees the lane when it reads this; without it the lane counts
                        // against this device until its silence runs out.
                        channel.finish()
                        await inbox.ciphertextSent(within: Self.closingLimit)
                    }
                    inbox.finish(nil)
                    _ = await session.value
                },
                ended: { await session.value })
        } catch {
            inbox.finish(RemoteError.disconnected)
            remove(routeKey)
            throw error
        }
    }

    private func send(_ frames: [Data], to serverID: String, lane: Data) async throws {
        guard lanes[lane] != nil, let socket, state == .connected else { throw RemoteError.disconnected }
        if frames.count == 1 { try await socket.send(destination: serverID, ciphertext: frames[0]) }
        else { try await socket.send(destination: serverID, ciphertexts: frames) }
    }

    private func remove(_ lane: Data) {
        lanes[lane] = nil
        wakeSlotWaiters()
    }

    private func hasRoom(_ serverID: String, _ use: LaneUse) -> Bool {
        let open = lanes.values.filter { $0.serverID == serverID }
        guard open.count < Self.lanesPerServer else { return false }
        return use == .request
            || open.filter { $0.use == .session }.count < Self.lanesPerServer - Self.lanesKeptForRequests
    }

    private func slotFreed(before deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw AccountError.tooManyConnections }
        let id = UUID()
        let timer = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            await self?.wakeSlotWaiter(id)
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { slotWaiters[id] = $0 }
        } onCancel: {
            Task { await self.wakeSlotWaiter(id) }
        }
        try Task.checkCancellation()
    }

    private func wakeSlotWaiter(_ id: UUID) { slotWaiters.removeValue(forKey: id)?.resume() }

    private func wakeSlotWaiters() {
        let waiting = slotWaiters.values
        slotWaiters = [:]
        for waiter in waiting { waiter.resume() }
    }

    private static func carry(
        _ wire: RelayTerminalTLS.Ciphertext, inbox: LaneInbox, carrier: NativeRelayCarrier,
        send: @escaping @Sendable ([Data]) async throws -> Void
    ) async throws {
        let outgoing = LaneOutbox()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while let bytes = await inbox.next() {
                    try await wire.output.write(ByteBuffer(bytes: bytes))
                }
            }
            group.addTask {
                do {
                    for try await buffer in wire.input {
                        try await outgoing.add(Data(buffer.readableBytesView))
                    }
                    await outgoing.finish()
                } catch {
                    inbox.finish(error)
                    await outgoing.finish()
                    throw error
                }
                // The other task says when the last of it has gone, and this one must outlast it.
                await inbox.closed()
            }
            group.addTask {
                var starts = true
                var sequence: UInt32 = 0
                // How many frames go at once, less on a link that takes long over them.
                var batch = 4
                do {
                    while true {
                        let pipelined = inbox.isPipelined
                        let chunks = await outgoing.take(pipelined ? batch : 1)
                        if chunks.isEmpty { break }
                        let frames = chunks.map { chunk in
                            guard pipelined else {
                                defer { starts = false }
                                return carrier.frame(chunk, starts: starts)
                            }
                            defer { sequence &+= 1 }
                            return carrier.frame(chunk, sequence: sequence)
                        }
                        let began = ContinuousClock.now
                        try await send(frames)
                        if pipelined {
                            batch = began.duration(to: .now) < .seconds(1) ? min(batch + 2, 12) : max(batch / 2, 1)
                        }
                    }
                    inbox.allCiphertextSent()
                } catch {
                    inbox.finish(error)
                    await outgoing.finish()
                    throw error
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    // MARK: Socket

    private func connected() async throws {
        try Task.checkCancellation()
        if active == false { throw RemoteError.offline }
        if state == .signedOut { throw RemoteError.authenticationRevoked }
        active = true
        start()
        if state == .connected { return }
        let id = UUID()
        let timeout = readyTimeout
        let watchdog = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.resolve(id, .failure(RemoteError.timedOut))
        }
        defer { watchdog.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
                if Task.isCancelled { resolve(id, .failure(CancellationError())) }
            }
        } onCancel: {
            Task { await self.resolve(id, .failure(CancellationError())) }
        }
    }

    private func resolve(_ id: UUID, _ result: Result<Void, Error>) {
        waiters.removeValue(forKey: id)?.resume(with: result)
    }

    private func resolveAll(_ result: Result<Void, Error>) {
        for id in Array(waiters.keys) { resolve(id, result) }
    }

    private func start() {
        guard runner == nil else { return }
        if state == .signedOut { report(.idle) }
        let id = UUID()
        runID = id
        runner = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let connected = await self?.runSocket(id) else { return }
                attempt = connected ? 0 : attempt + 1
                guard let delay = self?.reconnectDelay(attempt) else { return }
                do { try await Task.sleep(for: delay) } catch { return }
            }
        }
    }

    private func stop(_ next: State) async {
        runner?.cancel()
        runner = nil
        runID = UUID()
        let old = socket
        socket = nil
        closeLanes(RemoteError.disconnected)
        resolveAll(.failure(RemoteError.offline))
        report(next)
        await old?.disconnect()
    }

    /// One socket from connect to close. Returns whether it became ready, or nil to stop retrying.
    private func runSocket(_ id: UUID) async -> Bool? {
        guard id == runID else { return nil }
        report(.connecting)
        var ready = false
        var release: (@Sendable () -> Void)?
        var opened: (any AccountRelaySocket)?
        var failure: Error = RemoteError.disconnected
        do {
            let made = try makeSocket()
            release = made.release
            opened = made.socket
            socket = made.socket
            for try await event in try await made.socket.connect() {
                guard id == runID else { break }
                switch event {
                case .ready:
                    ready = true
                    report(.connected)
                    resolveAll(.success(()))
                case .unavailable(let endpoint):
                    for lane in lanes.values where lane.serverID == endpoint {
                        lane.inbox.finish(RemoteError.offline)
                    }
                case .frame(let frame):
                    route(frame)
                    // A socket that closed meanwhile still has accepted frames to hand over.
                    do { try await made.socket.acknowledge(frame.receipt) }
                    catch where RelayTerminalTLS.isTransportClose(error) {}
                }
            }
        } catch {
            failure = error
        }
        await opened?.disconnect()
        release?()
        guard id == runID else { return nil }
        socket = nil
        closeLanes(failure)
        resolveAll(.failure(failure))
        switch failure {
        case RemoteError.authenticationRevoked, RemoteError.authenticationRequired, RemoteError.server(status: 403):
            report(.signedOut)
            runner = nil
            return nil
        default:
            report(.offline(failure.localizedDescription))
            return ready
        }
    }

    private func route(_ frame: CloudflareRelayFrame.Incoming) {
        // The carrier header is the start flag and then the lane's generation.
        let key = Data(frame.ciphertext.dropFirst().prefix(16))
        guard let lane = lanes[key], lane.serverID == frame.sender else { return }
        // A header with nothing after it is a server saying it has no such lane, as one that was
        // restarted does. Nothing else would ever tell this end.
        if frame.ciphertext.count == Self.carrierHeader, frame.ciphertext.first == 0 {
            lane.inbox.finish(RemoteError.disconnected)
            return
        }
        guard let ciphertext = lane.carrier.serverCiphertext(frame.ciphertext) else { return }
        lane.inbox.push(Data(ciphertext))
    }

    private func closeLanes(_ error: Error) {
        for lane in lanes.values { lane.inbox.finish(error) }
        lanes.removeAll()
        wakeSlotWaiters()
    }

    private func report(_ next: State) {
        guard state != next else { return }
        state = next
        for continuation in stateContinuations.values { continuation.yield(next) }
    }
}

/// Ciphertext waiting for one lane, so a lane that is slow to read never delays the others. A lane
/// that falls too far behind is closed rather than left to grow.
final class LaneInbox: Sendable {
    private struct State {
        var chunks = ArraySlice<Data>()
        var bytes = 0
        var finished = false
        var failure: Error?
        var reader: CheckedContinuation<Data?, Never>?
        var closedWaiters: [CheckedContinuation<Void, Never>] = []
        var sent = false
        var sentWaiters: [CheckedContinuation<Void, Never>] = []
        var pipelined = false
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(limit: Int) { self.limit = limit }

    var isFinished: Bool { state.withLock { $0.finished } }
    var isPipelined: Bool { state.withLock { $0.pipelined } }
    func pipeline() { state.withLock { $0.pipelined = true } }
    var failure: Error? { state.withLock { $0.failure } }
    var reason: String? { failure?.localizedDescription }

    func push(_ data: Data) {
        let limit = self.limit
        let (reader, overflowed) = state.withLock { state -> (CheckedContinuation<Data?, Never>?, Bool) in
            guard !state.finished else { return (nil, false) }
            if let reader = state.reader {
                state.reader = nil
                return (reader, false)
            }
            state.chunks.append(data)
            state.bytes += data.count
            return (nil, state.bytes > limit)
        }
        reader?.resume(returning: data)
        if overflowed { finish(RemoteError.terminalOutputBehind) }
    }

    /// The first failure is the one reported.
    func finish(_ failure: Error?) {
        let (reader, waiters) = state.withLock { state in
            guard !state.finished else {
                return (CheckedContinuation<Data?, Never>?.none, [CheckedContinuation<Void, Never>]())
            }
            state.finished = true
            state.failure = failure
            state.chunks = []
            defer {
                state.reader = nil
                state.closedWaiters = []
            }
            return (state.reader, state.closedWaiters)
        }
        reader?.resume(returning: nil)
        for waiter in waiters { waiter.resume() }
        // Nothing more will leave a lane that has ended.
        allCiphertextSent()
    }

    /// This side's TLS session is over and everything it wrote has been handed to the socket.
    func allCiphertextSent() {
        let waiters = state.withLock { state in
            state.sent = true
            defer { state.sentWaiters = [] }
            return state.sentWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func ciphertextSent(within limit: Duration) async {
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            allCiphertextSent()
        }
        defer { timer.cancel() }
        await withCheckedContinuation { continuation in
            let sent = state.withLock { state in
                if !state.sent { state.sentWaiters.append(continuation) }
                return state.sent
            }
            if sent { continuation.resume() }
        }
    }

    /// nil once the lane has ended.
    func next() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> Data?? in
                    if let chunk = state.chunks.popFirst() {
                        state.bytes -= chunk.count
                        return .some(chunk)
                    }
                    guard !state.finished, !Task.isCancelled else { return .some(nil) }
                    state.reader = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let reader = state.withLock { state in
                defer { state.reader = nil }
                return state.reader
            }
            reader?.resume(returning: nil)
        }
    }

    func closed() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let finished = state.withLock { state in
                    if !state.finished { state.closedWaiters.append(continuation) }
                    return state.finished
                }
                if finished { continuation.resume() }
            }
        } onCancel: {
            finish(RemoteError.disconnected)
        }
    }
}

/// Ciphertext waiting for the socket, so that what has piled up can go together. It is a stream,
/// cut into frames as it leaves: kept as TLS handed it over, a full record and the few bytes it
/// adds would go as one full frame and one nearly empty, and half of each batch would be wasted.
struct LaneOutbox {
    private actor Held {
        private var bytes = Data()
        private var finished = false
        private var taker: CheckedContinuation<Void, Never>?
        private var adder: CheckedContinuation<Void, Never>?

        func add(_ chunk: Data, limit: Int) async throws {
            while bytes.count >= limit, !finished {
                await withCheckedContinuation { adder = $0 }
            }
            guard !finished else { throw RemoteError.disconnected }
            bytes.append(chunk)
            wakeTaker()
        }

        func take(_ count: Int, size: Int) async -> [Data] {
            while bytes.isEmpty, !finished {
                await withCheckedContinuation { taker = $0 }
            }
            var taken: [Data] = []
            while taken.count < count, !bytes.isEmpty {
                taken.append(Data(bytes.prefix(size)))
                bytes = Data(bytes.dropFirst(size))
            }
            adder?.resume()
            adder = nil
            return taken
        }

        func finish() {
            finished = true
            wakeTaker()
            adder?.resume()
            adder = nil
        }

        private func wakeTaker() {
            taker?.resume()
            taker = nil
        }
    }

    private static let limit = 64 * RelayTerminalTLS.maximumRecord
    private let held = Held()

    /// Waits while there is plenty already. One caller at a time, as for `take`.
    func add(_ bytes: Data) async throws { try await held.add(bytes, limit: Self.limit) }

    /// Waits for something, and is empty once there will be no more.
    func take(_ frames: Int) async -> [Data] {
        await held.take(frames, size: RelayTerminalTLS.maximumRecord)
    }

    func finish() async { await held.finish() }
}

/// One pinned TLS session with one server. It ends when the socket or the server goes away;
/// open another to carry on. `AccountServerClient` does that itself.
public final class RelayLane: AccountByteStream {
    public enum State: Equatable, Sendable {
        case open
        case closed(String?)
    }

    public let server: AccountLayout.Server
    public let incoming: AsyncThrowingStream<Data, Error>
    private let sendBytes: @Sendable (Data) async throws -> Void
    private let startPipelining: @Sendable () -> Void
    private let closeLane: @Sendable () async -> Void
    private let ended: @Sendable () async -> String?

    init(server: AccountLayout.Server, incoming: AsyncThrowingStream<Data, Error>,
         pipeline: @escaping @Sendable () -> Void,
         send: @escaping @Sendable (Data) async throws -> Void,
         close: @escaping @Sendable () async -> Void,
         ended: @escaping @Sendable () async -> String?) {
        self.server = server
        self.incoming = incoming
        startPipelining = pipeline
        sendBytes = send
        closeLane = close
        self.ended = ended
    }

    /// `open`, then `closed` with the reason once the lane ends.
    public var states: AsyncStream<State> {
        let ended = ended
        return AsyncStream { continuation in
            continuation.yield(.open)
            Task {
                continuation.yield(.closed(await ended()))
                continuation.finish()
            }
        }
    }

    /// Each call carries whole frames.
    public func send(_ bytes: Data) async throws { try await sendBytes(bytes) }

    public func close() async { await closeLane() }

    /// From here on frames are numbered and several go at once. Only for a server that said it
    /// takes them.
    func pipeline() { startPipelining() }
}
