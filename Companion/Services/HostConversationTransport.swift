import Foundation
import MyTermCore
import MyTermRemote

/// What keeps a conversation channel going, whichever route it takes.
protocol ConversationLink: Sendable {
    func suspend() async
    func resume() async
    func reset() async
    func close() async
}

extension RelayServerLink: ConversationLink {}

/// Conversations carried inside the link to a paired Mac. It is kept across reconnects of that
/// link: each connection hands it a sender, and it opens a new stream over each one.
actor HostConversationTransport: ConversationTransport, ConversationLink {
    typealias Sender = @Sendable (ConversationTunnelParameters) async throws -> Void

    static let maximumBufferedEvents = 256
    static let maximumBufferedBytes = 16 * 1_024 * 1_024

    nonisolated let events: AsyncStream<ConversationTransportEvent>
    /// The tunnel passes frames through unread, so it limits nothing the host can do.
    nonisolated let isRelayed = false

    private let buffer: EventBuffer
    private let now: @Sendable () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    /// One frame at a time, so terminal input is never behind more than one of them.
    private let sendGate = WorkspaceVisibilityGate()
    private var sender: Sender?
    private var streamID: UUID?
    /// Whether the host has said the current stream is connected.
    private var isUp = false
    private var upSince: ContinuousClock.Instant?
    private var reopenAttempt = 0
    private var retryingSince: ContinuousClock.Instant?
    private var reopen: Task<Void, Never>?
    private var suspended = false
    private var closed = false

    init(now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now },
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
        let buffer = EventBuffer()
        self.buffer = buffer
        events = AsyncStream(unfolding: { await buffer.next() })
    }

    /// A connection to the Mac is ready.
    func attach(_ sender: @escaping Sender) async {
        guard !closed else { return }
        await endStream(tellHost: false)
        self.sender = sender
        resetBackoff()
        await open()
    }

    /// The connection to the Mac has gone, and its stream with it.
    func detach() async {
        sender = nil
        await endStream(tellHost: false)
    }

    func receive(_ parameters: ConversationTunnelParameters) async {
        guard parameters.streamID == streamID else { return }
        switch parameters.action {
        case .connected:
            isUp = true
            upSince = now()
            await push(.connected)
        case .disconnected:
            // The host's own socket reconnects, and says `connected` again on this same stream.
            await lostConnection()
        case .frame:
            guard isUp, let kind = parameters.kind else { return }
            await push(.frame(ConversationFrame(kind: kind, payload: parameters.payload)))
        case .close:
            await endStream(tellHost: false)
            scheduleReopen()
        case .open:
            return
        }
    }

    func send(_ frame: ConversationFrame) async throws {
        guard await sendGate.acquire() else { throw CancellationError() }
        do {
            try await sendHoldingGate(frame)
        } catch {
            await sendGate.release()
            throw error
        }
        await sendGate.release()
    }

    private func sendHoldingGate(_ frame: ConversationFrame) async throws {
        try Task.checkCancellation()
        guard isUp, let streamID, let sender else { throw ConversationSessionError.disconnected }
        let parameters = ConversationTunnelParameters(streamID: streamID, action: .frame,
                                                      kind: frame.kind, payload: frame.payload)
        try parameters.validate()
        try await sender(parameters)
    }

    func reset() async {
        await endStream(tellHost: true)
        resetBackoff()
        await open()
    }

    func suspend() async {
        suspended = true
        await endStream(tellHost: true)
    }

    func resume() async {
        guard suspended, !closed else { return }
        suspended = false
        resetBackoff()
        await open()
    }

    func close() async {
        guard !closed else { return }
        closed = true
        await endStream(tellHost: true)
        sender = nil
        await buffer.finish()
    }

    private func open() async {
        guard let sender, streamID == nil, !suspended, !closed else { return }
        let stream = UUID()
        streamID = stream
        do {
            try await sender(ConversationTunnelParameters(streamID: stream, action: .open))
        } catch {
            guard streamID == stream else { return }
            streamID = nil
            await record("open failed", error.localizedDescription)
            scheduleReopen()
        }
    }

    private func endStream(tellHost: Bool) async {
        reopen?.cancel()
        reopen = nil
        let ending = streamID
        streamID = nil
        await lostConnection()
        guard tellHost, let ending, let sender else { return }
        do {
            try await sender(ConversationTunnelParameters(streamID: ending, action: .close))
        } catch {
            // The Mac drops the tunnel with the connection, so a close that cannot be sent is moot.
            await record("close not sent", error.localizedDescription)
        }
    }

    private func lostConnection() async {
        guard isUp else { return }
        isUp = false
        if ReconnectBackoff.countsAsStable(onlineFor: upSince.map { now() - $0 }) { resetBackoff() }
        upSince = nil
        await buffer.push(.disconnected)
    }

    private func push(_ event: ConversationTransportEvent) async {
        if await buffer.push(event) { return }
        // The reader is too far behind to keep what is queued, so it starts over from the replay.
        await record("buffer overflow", "starting a new stream")
        await buffer.clear()
        await endStream(tellHost: true)
        scheduleReopen()
    }

    private func scheduleReopen() {
        guard sender != nil, !suspended, !closed else { return }
        let retryingFor = retryingSince.map { now() - $0 } ?? .zero
        guard !ReconnectBackoff.hasGivenUp(retryingFor: retryingFor) else { return }
        if retryingSince == nil { retryingSince = now() }
        reopenAttempt += 1
        let delay = ReconnectBackoff.delay(forAttempt: reopenAttempt)
        let sleep = sleep
        reopen?.cancel()
        reopen = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            await self?.open()
        }
    }

    private func resetBackoff() {
        reopenAttempt = 0
        retryingSince = nil
    }

    private func record(_ message: String, _ detail: String) async {
        await DiagnosticsLog.shared.record(category: "conversation", message, detail: detail)
    }

    /// Bounded, and pulled one event at a time by the session.
    private actor EventBuffer {
        private var queued: [ConversationTransportEvent] = []
        private var bytes = 0
        private var waiter: CheckedContinuation<ConversationTransportEvent?, Never>?
        private var finished = false

        /// False when there is no room. Connection changes always fit, so the reader hears of them.
        @discardableResult
        func push(_ event: ConversationTransportEvent) -> Bool {
            guard !finished else { return true }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: event)
                return true
            }
            if case .frame(let frame) = event {
                guard queued.count < HostConversationTransport.maximumBufferedEvents,
                      bytes + frame.payload.count <= HostConversationTransport.maximumBufferedBytes else {
                    return false
                }
                bytes += frame.payload.count
            }
            queued.append(event)
            return true
        }

        /// Drops what has not been read, keeping the news that the connection changed.
        func clear() {
            queued.removeAll { if case .frame = $0 { true } else { false } }
            bytes = 0
        }

        func next() async -> ConversationTransportEvent? {
            if !queued.isEmpty {
                let event = queued.removeFirst()
                if case .frame(let frame) = event { bytes -= frame.payload.count }
                return event
            }
            guard !finished else { return nil }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { waiter = $0 }
            } onCancel: {
                Task { await self.finish() }
            }
        }

        func finish() {
            finished = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }
}
