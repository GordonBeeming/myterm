import Foundation

/// One file read over one connection, with several requests on their way at once, so that a large
/// file is not a round trip, and a new connection, for every 32 KiB.
actor AccountFileReader {
    struct Query: Encodable {
        let path: String
        let within: String?
        let offset: Int64
        let length: Int
    }

    /// Requests on their way at once: 512 KiB between one round trip and the next.
    private static let ahead = 16

    private let path: String
    private let within: String?
    private let open: AccountStreamOpener
    private let timeout: Duration
    private var frames: AccountFrames?
    private var size: Int64?
    private var version: String?
    /// Where the next request starts, and where the next reply has to.
    private var asked: Int64 = 0
    private var received: Int64 = 0
    private var finished = false

    init(path: String, within: String?, timeout: Duration, open: @escaping AccountStreamOpener) {
        self.path = path
        self.within = within
        self.timeout = timeout
        self.open = open
    }

    deinit {
        if let frames { Task { await frames.stream.close() } }
    }

    /// The next part in order, or nil after the last. An empty file is one empty part.
    func next() async throws -> AccountFileChunk? {
        guard !finished else { return nil }
        do {
            let chunk = try await frames == nil ? first() : following()
            received += Int64(chunk.data.count)
            if received >= chunk.size {
                finished = true
                await close()
            }
            return chunk
        } catch {
            finished = true
            await close()
            throw error
        }
    }

    func close() async {
        let frames = frames
        self.frames = nil
        await frames?.stream.close()
    }

    /// The first part alone, which says how much more there is to ask for. A server with no room
    /// for the connection handled nothing, so it is asked again until the deadline.
    private func first() async throws -> AccountFileChunk {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            do {
                let opened = AccountFrames(try await open())
                frames = opened
                try await request(0, on: opened)
                asked = Int64(AccountServerClient.maximumReadLength)
                return try await reply(on: opened)
            } catch AccountError.refused(AccountWire.capacityRefusal) {
                await close()
                guard ContinuousClock.now < deadline else { throw AccountError.tooManyConnections }
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func following() async throws -> AccountFileChunk {
        guard let frames, let size else { throw RemoteError.disconnected }
        let window = Int64(Self.ahead * AccountServerClient.maximumReadLength)
        while asked < size, asked - received < window {
            try await request(asked, on: frames)
            asked += Int64(AccountServerClient.maximumReadLength)
        }
        return try await reply(on: frames)
    }

    private func request(_ offset: Int64, on frames: AccountFrames) async throws {
        let query = Query(path: path, within: within, offset: offset,
                          length: AccountServerClient.maximumReadLength)
        try await frames.send(AccountWire.Request.readFile, try JSONEncoder().encode(query))
    }

    private func reply(on frames: AccountFrames) async throws -> AccountFileChunk {
        let payload = try await AccountServerClient.deadline(timeout, onExpiry: { await frames.stream.close() }) {
            try await frames.reply(AccountWire.Reply.file)
        }
        let chunk = try AccountServerClient.chunk(from: payload, at: received)
        // A file replaced by one of the same length is still another file.
        guard size == nil || (size == chunk.size && version == chunk.version) else { throw AccountError.fileChanged }
        version = chunk.version
        size = chunk.size
        // Every part but the last is whole, or the requests already sent would leave a gap.
        let expected = min(Int64(AccountServerClient.maximumReadLength), chunk.size - received)
        guard Int64(chunk.data.count) == max(expected, 0) else { throw AccountError.fileChanged }
        return chunk
    }
}
