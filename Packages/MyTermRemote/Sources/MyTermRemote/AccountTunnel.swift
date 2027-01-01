import Foundation

/// A raw TCP connection made by the server. Many share one connection to it, each with its own
/// window in both directions, so that a slow or silent one holds up no other.
public final class AccountTunnel: Sendable {
    /// Finishes when the far end closes, and throws if it failed. It is read as fast as this is.
    public let incoming: AsyncThrowingStream<Data, Error>
    private let mux: AccountTunnelMux
    private let stream: AccountTunnelMux.StreamID

    init(mux: AccountTunnelMux, stream: AccountTunnelMux.StreamID) {
        self.mux = mux
        self.stream = stream
        incoming = AsyncThrowingStream(unfolding: {
            try await withTaskCancellationHandler {
                try await mux.next(stream)
            } onCancel: {
                Task { await mux.close(stream) }
            }
        })
    }

    public func send(_ bytes: Data) async throws {
        try await mux.send(bytes, on: stream)
    }

    public func close() async {
        await mux.close(stream)
    }
}

/// The tunnels to one server, carried over one connection that opens with the first of them.
///
/// A connection may have 256 KiB on its way in each direction before the other side says it has
/// passed it on. The reader here therefore never waits on any one of them, and what it holds for
/// them is bounded.
actor AccountTunnelMux {
    struct StreamID: Hashable, Sendable {
        /// Connections are numbered within the link that carries them.
        let link: UUID
        let number: UInt32
    }

    static let window = 256 * 1_024
    private static let piece = 16 * 1_024
    /// Credit is returned in pieces of at least this, to keep the frames that carry it few.
    private static let grant = window / 8
    private static let idleLinger = Duration.seconds(30)

    private struct Connection {
        var opening: CheckedContinuation<Void, Error>?
        var chunks: [Data] = []
        var reading: CheckedContinuation<Data?, Error>?
        var sending: [CheckedContinuation<Void, Error>] = []
        /// What the server will still take.
        var room = AccountTunnelMux.window
        /// Bytes read here that the server has not been told about.
        var taken = 0
        /// Set once the server has ended it. What had arrived is still read.
        var end: Result<Void, Error>?
    }

    private struct Link {
        let id = UUID()
        let frames: AccountFrames
        var reader: Task<Void, Never>?
        /// The last write asked for, which the next one follows so that frames stay whole.
        var writing: Task<Void, Error>?
        var nextNumber: UInt32 = 1
    }

    private var link: Link?
    private var opening: Task<AccountFrames, Error>?
    private var connections: [StreamID: Connection] = [:]
    private var idle: Task<Void, Never>?

    func open(host: String, port: UInt16, timeout: Duration,
              lane: @escaping AccountStreamOpener) async throws -> AccountTunnel {
        struct Target: Encodable {
            let stream: UInt32
            let host: String
            let port: UInt16
        }
        let current = try await currentLink(lane)
        guard var link, link.id == current else { throw RemoteError.disconnected }
        let id = StreamID(link: link.id, number: link.nextNumber)
        link.nextNumber &+= 1
        self.link = link
        let payload = try JSONEncoder().encode(Target(stream: id.number, host: host, port: port))
        connections[id] = Connection()
        idle?.cancel()
        let expiry = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.expire(id)
        }
        defer { expiry.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { opened in
                    connections[id]?.opening = opened
                    enqueue(AccountWire.Request.tunnelOpen, payload, on: id.link)
                }
            } onCancel: {
                Task { await self.close(id) }
            }
        } catch {
            forget(id)
            throw error
        }
        return AccountTunnel(mux: self, stream: id)
    }

    func next(_ id: StreamID) async throws -> Data? {
        guard var connection = connections[id] else { return nil }
        if !connection.chunks.isEmpty {
            let chunk = connection.chunks.removeFirst()
            connections[id] = connection
            took(chunk.count, on: id)
            return chunk
        }
        if let end = connection.end {
            forget(id)
            try end.get()
            return nil
        }
        let chunk = try await withCheckedThrowingContinuation { reading in
            connections[id]?.reading = reading
        }
        if let chunk { took(chunk.count, on: id) }
        return chunk
    }

    func send(_ bytes: Data, on id: StreamID) async throws {
        var offset = 0
        while offset < bytes.count {
            guard let connection = connections[id], connection.end == nil, link?.id == id.link else {
                throw RemoteError.disconnected
            }
            let count = min(connection.room, Self.piece, bytes.count - offset)
            guard count > 0 else {
                try await withCheckedThrowingContinuation { room in
                    connections[id]?.sending.append(room)
                }
                continue
            }
            connections[id]?.room -= count
            let piece = Data(bytes.dropFirst(offset).prefix(count))
            offset += count
            guard let write = enqueue(AccountWire.Request.tunnelData, Self.number(id) + piece, on: id.link) else {
                throw RemoteError.disconnected
            }
            try await write.value
        }
    }

    func close(_ id: StreamID) {
        guard let connection = connections[id] else { return }
        if connection.end == nil { enqueue(AccountWire.Request.tunnelEnd, Self.number(id), on: id.link) }
        forget(id)
    }

    /// Ends the connection that carries the tunnels, and with it all of them.
    func shutDown() async {
        guard let link else { return }
        drop(link.id, RemoteError.disconnected)
        await link.frames.stream.close()
    }

    private func took(_ count: Int, on id: StreamID) {
        guard let connection = connections[id], connection.end == nil else { return }
        let taken = connection.taken + count
        guard taken >= Self.grant else {
            connections[id]?.taken = taken
            return
        }
        connections[id]?.taken = 0
        enqueue(AccountWire.Request.tunnelCredit, Self.number(id) + Self.bytes(UInt32(taken)), on: id.link)
    }

    private func currentLink(_ lane: @escaping AccountStreamOpener) async throws -> UUID {
        if let link { return link.id }
        let task = opening ?? Task { AccountFrames(try await lane()) }
        opening = task
        let frames: AccountFrames
        do {
            frames = try await task.value
        } catch {
            if opening == task { opening = nil }
            throw error
        }
        // Several may have waited for the one lane; the first of them to get here takes it.
        if let link { return link.id }
        guard opening == task else { throw RemoteError.disconnected }
        opening = nil
        var link = Link(frames: frames)
        let id = link.id
        link.reader = Task { [weak self] in
            var failure: Error = RemoteError.disconnected
            do {
                while let frame = try await frames.next() {
                    try await self?.receive(frame.kind, frame.payload, on: id)
                }
            } catch {
                failure = error
            }
            await self?.drop(id, failure)
            await frames.stream.close()
        }
        self.link = link
        return id
    }

    private func receive(_ kind: UInt8, _ payload: Data, on link: UUID) throws {
        struct Ending: Decodable {
            let stream: UInt32
            let error: String?
        }
        switch kind {
        case AccountWire.Reply.tunnelOpened:
            let id = StreamID(link: link, number: try Self.integer(payload, at: 0))
            let opened = connections[id]?.opening
            connections[id]?.opening = nil
            opened?.resume()
        case AccountWire.Reply.tunnelData:
            let id = StreamID(link: link, number: try Self.integer(payload, at: 0))
            let data = Data(payload.dropFirst(4))
            guard let connection = connections[id] else { return }
            if let reading = connection.reading {
                connections[id]?.reading = nil
                reading.resume(returning: data)
            } else {
                // A server that keeps to its window never fills this far.
                guard connection.chunks.reduce(data.count, { $0 + $1.count }) <= Self.window else {
                    throw RemoteError.messageTooLarge
                }
                connections[id]?.chunks.append(data)
            }
        case AccountWire.Reply.tunnelCredit:
            let id = StreamID(link: link, number: try Self.integer(payload, at: 0))
            let more = Int(try Self.integer(payload, at: 4))
            guard let connection = connections[id] else { return }
            connections[id]?.room = min(connection.room + more, Self.window)
            connections[id]?.sending = []
            for waiting in connection.sending { waiting.resume() }
        case AccountWire.Reply.tunnelEnded:
            let ending = try AccountWire.decode(Ending.self, from: payload)
            end(StreamID(link: link, number: ending.stream),
                ending.error.map { .failure(AccountError.refused($0)) } ?? .success(()))
        case AccountWire.Reply.end:
            throw AccountError.refused(String(decoding: payload, as: UTF8.self))
        case AccountWire.Reply.layoutChanged:
            return
        default:
            throw RemoteError.invalidResponse
        }
    }

    private func end(_ id: StreamID, _ result: Result<Void, Error>) {
        guard var connection = connections[id] else { return }
        connection.end = result
        let opened = connection.opening
        let reading = connection.reading
        let sending = connection.sending
        connection.opening = nil
        connection.reading = nil
        connection.sending = []
        connections[id] = connection
        if let opened {
            forget(id)
            switch result {
            case .failure(let error): opened.resume(throwing: error)
            case .success: opened.resume(throwing: RemoteError.disconnected)
            }
        }
        if let reading {
            forget(id)
            reading.resume(with: result.map { nil })
        }
        for waiting in sending { waiting.resume(throwing: RemoteError.disconnected) }
    }

    private func expire(_ id: StreamID) {
        guard connections[id]?.opening != nil else { return }
        enqueue(AccountWire.Request.tunnelEnd, Self.number(id), on: id.link)
        end(id, .failure(RemoteError.timedOut))
    }

    private func forget(_ id: StreamID) {
        guard let connection = connections.removeValue(forKey: id) else { return }
        connection.opening?.resume(throwing: CancellationError())
        connection.reading?.resume(returning: nil)
        for waiting in connection.sending { waiting.resume(throwing: CancellationError()) }
        if connections.isEmpty { linger() }
    }

    /// A link with nothing on it gives its place back after a while.
    private func linger() {
        idle?.cancel()
        idle = Task { [weak self] in
            do { try await Task.sleep(for: Self.idleLinger) } catch { return }
            await self?.closeIfIdle()
        }
    }

    private func closeIfIdle() async {
        guard connections.isEmpty else { return }
        await shutDown()
    }

    private func drop(_ id: UUID, _ error: Error) {
        guard link?.id == id else { return }
        link?.reader?.cancel()
        link = nil
        for stream in Array(connections.keys) where stream.link == id {
            end(stream, .failure(error))
        }
    }

    /// Queues one frame behind those already queued. A link that fails to write is dropped.
    @discardableResult
    private func enqueue(_ kind: UInt8, _ payload: Data, on id: UUID) -> Task<Void, Error>? {
        guard let current = link, current.id == id else { return nil }
        let previous = current.writing
        let frames = current.frames
        let write = Task { [weak self] in
            if let previous { try await previous.value }
            do {
                try await frames.send(kind, payload)
            } catch {
                await self?.drop(id, error)
                throw error
            }
        }
        link?.writing = write
        return write
    }

    private static func number(_ id: StreamID) -> Data { bytes(id.number) }

    private static func bytes(_ value: UInt32) -> Data {
        var big = value.bigEndian
        return withUnsafeBytes(of: &big) { Data($0) }
    }

    private static func integer(_ payload: Data, at offset: Int) throws -> UInt32 {
        let part = payload.dropFirst(offset).prefix(4)
        guard part.count == 4 else { throw RemoteError.invalidResponse }
        return part.reduce(0) { $0 << 8 | UInt32($1) }
    }
}
