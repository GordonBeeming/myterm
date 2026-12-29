import Foundation
import os

public enum RelayConversationEvent: Sendable {
    case connected
    case disconnected
    case frame(RelayConversationFrame)
}

/// The one owner of a server's relay stream. Frames are read once and handed to the terminal or
/// the conversation channel, and every write goes through here, so one relay connection carries a
/// terminal and conversations at the same time and either can end without ending the other.
public actor RelayServerLink {
    /// The conversation channel. It has one reader, and holding it does not keep the link alive.
    public nonisolated let conversationQueue: RelayConversationQueue
    public nonisolated var conversationEvents: AsyncStream<RelayConversationEvent> {
        let queue = conversationQueue
        return AsyncStream(unfolding: { await queue.next() })
    }

    private enum TerminalRequest {
        static let view: UInt8 = 6
        static let detach: UInt8 = 10
        static let checkpointView: UInt8 = 12
        static let sequencedView: UInt8 = 18
        static let sessions: UInt8 = 20
    }

    private enum TerminalReply {
        static let kinds: ClosedRange<UInt8> = 0x81...0x91
        static let end: UInt8 = 0x83
        static let sessions: UInt8 = 0x8a
        static let outputBehind: UInt8 = 0x91
    }

    private struct Terminal {
        let id = UUID()
        let mailbox: RelayTerminalMailbox
        var attachRequested = false
        var listsOutstanding = 0
        /// The server has ended this terminal's stream; nothing more will arrive for it.
        var ended = false
    }

    private let open: RelayServerOpener
    private let reconnectDelay: @Sendable (Int) -> Duration
    private let drainTimeout: Duration
    private let terminalBacklogLimit: Int
    private let writeTimeout: Duration

    private var connectionID: UUID?
    private var connectionTask: Task<Void, Never>?
    private var stream: (any RelayServerByteStream)?
    private var connectionWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var writeTail: Task<Void, Never>?
    /// Callers whose write has not finished, resumed by the write or by its connection closing.
    private var writeWaiters: [UUID: (caller: CheckedContinuation<Void, Error>, watchdog: Task<Void, Never>)] = [:]
    private var terminal: Terminal?
    /// A detached terminal whose remaining replies are still on the way.
    private var draining: UUID?
    private var drainWaiters: [CheckedContinuation<Void, Never>] = []
    private var staleLists = 0
    private var wantsConversations = false
    private var suspended = false
    private var closed = false
    private var reconnectAttempt = 0
    private var reconnectTask: Task<Void, Never>?
    public private(set) var ignoredFrameCount = 0

    public init(
        open: @escaping RelayServerOpener,
        reconnectDelay: @escaping @Sendable (Int) -> Duration = { .seconds(min(1 << min($0, 5), 30)) },
        drainTimeout: Duration = .seconds(5),
        terminalBacklogLimit: Int = 1 << 20,
        conversationBacklogLimit: Int = 8 << 20,
        // Shorter than the deadline of a conversation request, so nothing reported as
        // unanswered is still waiting to be sent.
        writeTimeout: Duration = .seconds(20)
    ) {
        conversationQueue = RelayConversationQueue(limit: conversationBacklogLimit)
        self.writeTimeout = writeTimeout
        self.open = open
        self.reconnectDelay = reconnectDelay
        self.drainTimeout = drainTimeout
        self.terminalBacklogLimit = terminalBacklogLimit
    }

    deinit {
        connectionTask?.cancel()
        reconnectTask?.cancel()
        conversationQueue.finish()
    }

    // MARK: Terminal

    /// One terminal at a time: opening another detaches the one before. `use` sees the same typed
    /// owner as a connection of its own would give it.
    public func withTerminal<Output: Sendable>(
        clientID: UUID,
        _ use: @escaping @Sendable (NativeRelayTerminalOwner) async throws -> Output
    ) async throws -> Output {
        let (id, mailbox) = try await openTerminal()
        let owner = NativeRelayTerminalOwner(
            incoming: AsyncThrowingStream(unfolding: { try await mailbox.next() }),
            clientID: clientID,
            send: { [weak self] bytes in
                guard let self else { throw RemoteError.disconnected }
                try await self.sendTerminal(bytes, terminal: id)
            })
        do {
            let output = try await use(owner)
            await releaseTerminal(id)
            return output
        } catch {
            await releaseTerminal(id)
            throw error
        }
    }

    private func openTerminal() async throws -> (UUID, RelayTerminalMailbox) {
        // Another caller can take the stream during any suspension here, so everything is checked
        // again after each one, and the terminal is installed with none in between.
        while true {
            try Task.checkCancellation()
            if let previous = terminal?.id {
                await releaseTerminal(previous)
                continue
            }
            try await connected()
            if draining != nil {
                await withCheckedContinuation { drainWaiters.append($0) }
                continue
            }
            guard stream != nil, terminal == nil else { continue }
            let next = Terminal(mailbox: RelayTerminalMailbox(limit: terminalBacklogLimit))
            terminal = next
            return (next.id, next.mailbox)
        }
    }

    private func sendTerminal(_ bytes: Data, terminal id: UUID) async throws {
        guard terminal?.id == id, terminal?.ended == false, let kind = bytes.first else {
            throw RemoteError.disconnected
        }
        // Counted only once it is really going out: what was never sent gets no reply to expect,
        // and nothing queued for a released terminal may follow its DETACH.
        try await write(bytes) { link in
            guard link.terminal?.id == id, link.terminal?.ended == false else { throw RemoteError.disconnected }
            switch kind {
            case TerminalRequest.view, TerminalRequest.checkpointView, TerminalRequest.sequencedView:
                link.terminal?.attachRequested = true
            case TerminalRequest.sessions:
                link.terminal?.listsOutstanding += 1
            default:
                break
            }
        }
    }

    private func releaseTerminal(_ id: UUID) async {
        guard let released = terminal, released.id == id else { return }
        terminal = nil
        await retire(released)
        await released.mailbox.finish(RemoteError.disconnected)
    }

    /// Takes a finished terminal off the stream. It marks the stream as draining before it first
    /// suspends, so a terminal opened meanwhile cannot read the old one's replies.
    private func retire(_ released: Terminal) async {
        // With nothing else on the connection, closing it is how a terminal has always detached.
        guard wantsConversations else {
            dropConnection()
            return
        }
        guard !released.ended, stream != nil else { return }
        if released.attachRequested {
            await detach()
        } else {
            staleLists += released.listsOutstanding
        }
    }

    /// Ends the terminal's side of the shared stream and discards what is still arriving for it.
    private func detach() async {
        let token = UUID()
        draining = token
        do {
            // Leaving a terminal cancels its task, and its DETACH still has to go out: a task of
            // its own does not inherit that.
            try await Task { try await write(NativeTerminalWire.frame(TerminalRequest.detach, payload: Data())) }.value
        } catch {
            // Without the detach the server side is in an unknown state; a new connection is not.
            dropConnection()
            return
        }
        let timeout = drainTimeout
        Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.drainTimedOut(token)
        }
    }

    private func drainTimedOut(_ token: UUID) {
        guard draining == token else { return }
        dropConnection()
    }

    private func finishDraining() {
        draining = nil
        let waiters = drainWaiters
        drainWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    // MARK: Conversations

    /// Keeps the connection up, reconnecting as needed, until `close`.
    public func startConversations() {
        guard !closed else { return }
        let started = !wantsConversations
        wantsConversations = true
        if stream != nil {
            if started { conversationQueue.push(.connected) }
        } else if !suspended {
            connect()
        }
    }

    public func sendConversation(_ frame: RelayConversationFrame) async throws {
        guard RelayConversationFrame.requestKinds.contains(frame.kind) else { throw RemoteError.invalidMessage }
        guard wantsConversations, stream != nil else { throw RemoteError.disconnected }
        try await write(NativeTerminalWire.frame(frame.kind, payload: frame.payload))
    }

    // MARK: Lifetime

    /// Closes the connection, e.g. when the app leaves the screen. Work on the server carries on.
    public func suspend() {
        suspended = true
        dropConnection()
    }

    public func resume() {
        guard suspended, !closed else { return }
        suspended = false
        if wantsConversations { connect() }
    }

    /// Replaces a connection that has stopped answering. Conversations catch up on the new one.
    public func reset() {
        dropConnection()
        // Not left to the backoff, and also right when a backoff was all there was.
        if wantsConversations { connect() }
    }

    /// Ends both channels for good and returns once the connection has closed.
    public func close() async {
        closed = true
        let task = connectionTask
        dropConnection()
        conversationQueue.finish()
        await task?.value
    }

    private func connected() async throws {
        guard !closed, !suspended else { throw RemoteError.disconnected }
        if stream != nil { return }
        connect()
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if stream != nil {
                    continuation.resume()
                } else {
                    connectionWaiters[waiter] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiter) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        connectionWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func connect() {
        guard connectionID == nil, !closed, !suspended else { return }
        reconnectTask?.cancel()
        reconnectTask = nil
        let id = UUID()
        connectionID = id
        // The previous connection holds this device's one relay socket until it has closed.
        let previous = connectionTask
        connectionTask = Task { [weak self, open] in
            await previous?.value
            let failure = await Self.carry(id, open: open, link: { [weak self] in self })
            await self?.ended(id, failure: failure)
        }
    }

    /// Returns why the connection is over. The link is only held while it handles something, so
    /// one that nobody else holds is freed, and closes, while its connection is still open.
    private static func carry(_ id: UUID, open: RelayServerOpener,
                              link: @escaping @Sendable () -> RelayServerLink?) async -> any Error {
        do {
            try Task.checkCancellation()
            try await open { stream in
                try await link()?.adopt(stream, connection: id)
                var splitter = RelayFrameSplitter()
                for try await record in stream.incoming {
                    for frame in try splitter.append(record) {
                        await link()?.route(frame, connection: id)
                    }
                }
            }
        } catch {
            return error
        }
        return RemoteError.disconnected
    }

    private func adopt(_ stream: any RelayServerByteStream, connection: UUID) throws {
        guard connectionID == connection else { throw CancellationError() }
        self.stream = stream
        if wantsConversations { conversationQueue.push(.connected) }
        let waiters = connectionWaiters.values
        connectionWaiters = [:]
        for waiter in waiters { waiter.resume() }
    }

    private func route(_ frame: Data, connection: UUID) async {
        guard connectionID == connection, let kind = frame.first else { return }
        let payload = frame.dropFirst(5)
        if RelayConversationFrame.replyKinds.contains(kind), wantsConversations {
            reconnectAttempt = 0
            conversationQueue.push(.frame(RelayConversationFrame(kind: kind, payload: Data(payload))))
        } else if TerminalReply.kinds.contains(kind) {
            await routeTerminal(frame, kind: kind, isEmpty: payload.isEmpty)
        } else {
            ignoredFrameCount += 1
        }
    }

    private func routeTerminal(_ frame: Data, kind: UInt8, isEmpty: Bool) async {
        let ends = kind == TerminalReply.end || (kind == TerminalReply.outputBehind && isEmpty)
        // Nothing older than the end of a stream can still arrive.
        if ends { staleLists = 0 }
        if draining != nil {
            if ends { finishDraining() }
            return
        }
        if staleLists > 0, kind == TerminalReply.sessions, terminal?.attachRequested != true {
            staleLists -= 1
            return
        }
        guard let current = terminal, !current.ended else {
            ignoredFrameCount += 1
            return
        }
        if kind == TerminalReply.sessions, !current.attachRequested, current.listsOutstanding > 0 {
            terminal?.listsOutstanding -= 1
        }
        if ends { terminal?.ended = true }
        let accepted = await current.mailbox.append(frame)
        guard !accepted, terminal?.id == current.id else { return }
        // Only this terminal is behind, so only it starts again.
        await current.mailbox.finish(RemoteError.terminalOutputBehind)
        await releaseTerminal(current.id)
    }

    /// Writes go out one at a time, on the connection they were made for. One that has not started
    /// is abandoned when its caller is cancelled or that connection closes, and one that takes too
    /// long closes the connection, so nothing is sent long after its caller gave up. A caller never
    /// waits past its connection, even for a send that does not return. `commit` runs as the
    /// bytes are about to go, and can refuse them.
    private func write(
        _ bytes: Data,
        commit: @escaping @Sendable (isolated RelayServerLink) throws -> Void = { _ in }
    ) async throws {
        guard let stream, let connection = connectionID else { throw RemoteError.disconnected }
        let previous = writeTail
        let abandoned = OSAllocatedUnfairLock(initialState: false)
        let timeout = writeTimeout
        let waiter = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let watchdog = Task { [weak self] in
                    do { try await Task.sleep(for: timeout) } catch { return }
                    await self?.writeStalled(on: connection)
                }
                writeWaiters[waiter] = (continuation, watchdog)
                writeTail = Task { [weak self] in
                    await previous?.value
                    do {
                        if abandoned.withLock({ $0 }) { throw CancellationError() }
                        guard let self, await self.connectionID == connection else {
                            throw RemoteError.disconnected
                        }
                        try await commit(self)
                        try await stream.send(bytes)
                        await self.finishWrite(waiter, .success(()))
                    } catch {
                        await self?.finishWrite(waiter, .failure(error))
                    }
                }
            }
        } onCancel: {
            abandoned.withLock { $0 = true }
        }
    }

    private func finishWrite(_ id: UUID, _ result: Result<Void, any Error>) {
        guard let waiter = writeWaiters.removeValue(forKey: id) else { return }
        waiter.watchdog.cancel()
        waiter.caller.resume(with: result)
    }

    private func writeStalled(on connection: UUID) {
        guard connectionID == connection else { return }
        dropConnection()
    }

    private func dropConnection() {
        reconnectTask?.cancel()
        reconnectTask = nil
        guard let id = connectionID else { return }
        connectionTask?.cancel()
        ended(id, failure: RemoteError.disconnected)
    }

    private func ended(_ id: UUID, failure: any Error) {
        guard connectionID == id else { return }
        connectionID = nil
        let wasConnected = stream != nil
        stream = nil
        writeTail = nil
        for id in Array(writeWaiters.keys) { finishWrite(id, .failure(RemoteError.disconnected)) }
        staleLists = 0
        if wasConnected, wantsConversations { conversationQueue.push(.disconnected) }
        if let lost = terminal {
            terminal = nil
            Task { await lost.mailbox.finish(failure) }
        }
        finishDraining()
        let waiters = connectionWaiters.values
        connectionWaiters = [:]
        for waiter in waiters { waiter.resume(throwing: failure) }
        guard wantsConversations, !closed, !suspended else { return }
        let delay = reconnectDelay(reconnectAttempt)
        reconnectAttempt += 1
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.connect()
        }
    }
}

/// The terminal's replies waiting to be read, bounded so a stuck reader cannot grow without limit.
actor RelayTerminalMailbox {
    private let limit: Int
    private var queued: [Data] = []
    private var queuedBytes = 0
    private var failure: (any Error)?
    private var waiter: CheckedContinuation<Data, Error>?

    init(limit: Int) { self.limit = limit }

    /// False when the reader has fallen too far behind for this frame to be kept.
    func append(_ frame: Data) -> Bool {
        guard failure == nil else { return true }
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: frame)
            return true
        }
        guard queued.isEmpty || queuedBytes + frame.count <= limit else { return false }
        queued.append(frame)
        queuedBytes += frame.count
        return true
    }

    /// Frames already queued are still read before the failure, except after falling behind.
    func finish(_ error: any Error) {
        if error as? RemoteError == .terminalOutputBehind {
            queued = []
            queuedBytes = 0
        }
        if failure == nil { failure = error }
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func next() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if !queued.isEmpty {
                    let frame = queued.removeFirst()
                    queuedBytes -= frame.count
                    continuation.resume(returning: frame)
                } else if let failure {
                    continuation.resume(throwing: failure)
                } else if waiter != nil {
                    continuation.resume(throwing: RemoteError.invalidMessage)
                } else {
                    waiter = continuation
                }
            }
        } onCancel: {
            Task { await self.cancel() }
        }
    }

    private func cancel() {
        waiter?.resume(throwing: CancellationError())
        waiter = nil
    }
}
