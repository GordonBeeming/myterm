import Foundation

/// One terminal session on screen. Iterating `events` attaches it and drives it.
public actor AccountTerminal {
    public enum Event: Sendable {
        /// Sent on every attach. Replace the screen with the checkpoint, then call `acknowledgeCheckpoint`.
        case attached(NativeRelayTerminalOwner.Attachment)
        case output(Data)
        case geometry(columns: UInt16, rows: UInt16)
        case control(NativeTerminalWire.Controller, rejected: Bool)
        /// Reattaching; input is refused until the next `attached`.
        case reconnecting(String)
        /// The session is over. No more events follow.
        case ended(String)
    }

    public nonisolated let session: UUID
    private let clientID: UUID
    private let open: @Sendable (Duration) async throws -> any AccountByteStream
    private var opening: Task<any AccountByteStream, Error>?
    /// Set when the server had no room, so that the next attempt waits for some.
    private var full = false
    private let retryDelay: @Sendable (Int) -> Duration
    private var stream: (any AccountByteStream)?
    private var owner: NativeRelayTerminalOwner?
    private var attempt = 0
    private var finished = false
    private var waiting: Task<Void, Never>?

    init(clientID: UUID, session: UUID,
         open: @escaping @Sendable (Duration) async throws -> any AccountByteStream,
         retryDelay: @escaping @Sendable (Int) -> Duration = { .seconds(min(1 << min($0, 5), 30)) }) {
        self.clientID = clientID
        self.session = session
        self.open = open
        self.retryDelay = retryDelay
    }

    /// Read by one consumer. Nothing is taken from the server faster than it is taken from here.
    public nonisolated var events: AsyncStream<Event> {
        AsyncStream(unfolding: { [weak self] in await self?.next() })
    }

    private func next() async -> Event? {
        guard !finished, !Task.isCancelled else { return nil }
        if let owner {
            do {
                switch try await owner.nextEvent() {
                case .output(let data): return .output(data)
                case .geometry(let columns, let rows): return .geometry(columns: columns, rows: rows)
                case .control(let controller, let rejected): return .control(controller, rejected: rejected)
                }
            } catch {
                await drop()
                guard !finished else { return nil }
                return .reconnecting(error.localizedDescription)
            }
        }
        return await attach()
    }

    private func attach() async -> Event? {
        if attempt > 0 {
            let delay = retryDelay(attempt - 1)
            let sleep = Task<Void, Never> {
                do { try await Task.sleep(for: delay) } catch {}
            }
            waiting = sleep
            await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
            waiting = nil
        }
        guard !finished, !Task.isCancelled else { return nil }
        attempt += 1
        do {
            let stream = try await connect()
            guard !finished else {
                await stream.close()
                return nil
            }
            self.stream = stream
            let owner = NativeRelayTerminalOwner(incoming: stream.incoming, clientID: clientID,
                                                 send: { try await stream.send($0) })
            // Listing first also learns whether this server can number its output.
            guard try await owner.sessions().contains(session) else {
                await close()
                return .ended("This terminal session is no longer running.")
            }
            let attachment = try await owner.attach(sessionID: session)
            guard !finished else { return nil }
            self.owner = owner
            attempt = 1
            return .attached(attachment)
        } catch {
            await drop()
            guard !finished else { return nil }
            return .reconnecting(error.localizedDescription)
        }
    }

    /// The first try fails at once when every connection is in use, so the person is told why;
    /// later ones wait until one is given back.
    private func connect() async throws -> any AccountByteStream {
        let open = open
        let wait: Duration = full ? .seconds(86_400) : .zero
        let opening = Task { try await open(wait) }
        self.opening = opening
        defer { self.opening = nil }
        do {
            let stream = try await withTaskCancellationHandler {
                try await opening.value
            } onCancel: {
                opening.cancel()
            }
            full = false
            return stream
        } catch AccountError.tooManyConnections {
            full = true
            // Waiting starts straight away; the delay is for failures that need time to pass.
            attempt = 0
            throw AccountError.tooManyConnections
        }
    }

    private func drop() async {
        owner = nil
        let old = stream
        stream = nil
        await old?.close()
    }

    private func attached() throws -> NativeRelayTerminalOwner {
        guard let owner else { throw RemoteError.disconnected }
        return owner
    }

    public func acknowledgeCheckpoint(_ sequence: UInt64) async throws {
        try await attached().acknowledgeCheckpoint(sequence)
    }

    public func setControl(_ take: Bool) async throws { try await attached().setControl(take) }

    public func sendInput(_ input: Data) async throws { try await attached().sendInput(input) }

    public func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {
        try await attached().resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
    }

    /// Detaches and leaves the session running.
    public func close() async {
        finished = true
        waiting?.cancel()
        opening?.cancel()
        if let stream {
            do {
                try await stream.send(NativeTerminalWire.frame(AccountWire.Request.detach, payload: Data()))
            } catch {
                // The connection is already gone, so there is nothing left attached.
            }
        }
        await drop()
    }
}
