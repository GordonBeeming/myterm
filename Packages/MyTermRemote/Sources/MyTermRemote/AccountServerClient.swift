import Foundation
import os

public struct AccountSession: Codable, Equatable, Sendable, Identifiable {
    public enum AgentState: String, Codable, Sendable {
        case working, awaitingInput
        /// Ended its turn, and nothing has been asked of it since.
        case finished
        /// Running with no turn behind it.
        case idle
    }
    public var id: String
    public var running: Bool
    public var title: String?
    public var directory: String?
    public var agent: String?
    public var agentState: AgentState?
    /// The program in front of the shell. Nil at a prompt.
    public var process: String?
    /// "ready" when the agent there comes back by itself after a restart or an update, otherwise why
    /// not. Nil without an agent, or from an older server.
    public var agentResume: String?
    /// Codes for what the agent there lost when the server brought it back. Nil when nothing was.
    public var agentNotKept: [String]?
    /// When the agent changed state or the terminal last printed, in milliseconds since 1970.
    public var changedAt: Int64?
    /// When the agent came into its state. Output alone does not move it.
    public var agentSince: Int64?

    /// Something an agent was started with and came back without.
    public enum AgentLoss: String, CaseIterable, Sendable { case permissionMode, pluginMissing, launchOptions }

    /// Codes a newer server adds are left out.
    public var agentLosses: [AgentLoss] { (agentNotKept ?? []).compactMap(AgentLoss.init(rawValue:)) }
}

/// What a new terminal session starts with. Anything left nil is the server's own default.
public struct AccountLaunchRequest: Equatable, Sendable {
    public var sessionID: UUID
    public var directory: String?
    public var shell: String?
    public var arguments: [String]?
    public var columns: UInt16
    public var rows: UInt16
    public var cellWidth: UInt16
    public var cellHeight: UInt16
    public var environment: [String: String]?
    /// Text the new terminal shows above its shell, such as what a stopped one last showed.
    public var history: String?

    public init(sessionID: UUID = UUID(), directory: String? = nil, shell: String? = nil,
                arguments: [String]? = nil, columns: UInt16 = 80, rows: UInt16 = 24,
                cellWidth: UInt16 = 8, cellHeight: UInt16 = 16,
                environment: [String: String]? = nil, history: String? = nil) {
        self.sessionID = sessionID
        self.directory = directory
        self.shell = shell
        self.arguments = arguments
        self.columns = columns
        self.rows = rows
        self.cellWidth = cellWidth
        self.cellHeight = cellHeight
        self.environment = environment
        self.history = history
    }
}

public struct AccountFileChunk: Equatable, Sendable {
    /// The whole file's size.
    public let size: Int64
    public let offset: Int64
    public let data: Data
    /// Differs once the path holds another file or other contents. nil from an older server.
    /// Whoever reads in parts of their own compares it between them.
    public let version: String?

    public init(size: Int64, offset: Int64, data: Data, version: String? = nil) {
        self.version = version
        self.size = size
        self.offset = offset
        self.data = data
    }
}

/// Everything one client asks of one server. Each terminal, tunnel and request takes a connection of
/// its own, so several run at once.
public actor AccountServerClient {
    public static let capability = "myterm-account-v1"
    public static let maximumReadLength = 32_768
    public static let maximumImageSize = 20 * 1_024 * 1_024
    public static let maximumFileSize = 100 * 1_024 * 1_024
    private static let uploadPiece = 24_000
    private static let uploadAttempts = 3
    /// However many a server offers to take at once. Enough to fill a slow link; more would only
    /// be held in memory, here and there, and have to be sent again after a lost frame.
    static let maximumUploadWindow = 32
    private static let maximumSessionPages = 64

    /// The id the server's terminal owner knows this device by.
    public nonisolated let clientID: UUID
    /// For one request, and for what stays open.
    private nonisolated let open: AccountStreamOpener
    private nonisolated let openSession: AccountStreamOpener
    /// For a terminal, given how long it may wait for a connection to be free.
    private nonisolated let openTerminal: @Sendable (Duration) async throws -> any AccountByteStream
    private static let capacityRetry = Duration.milliseconds(250)
    private let timeout: Duration
    private var supported = false
    nonisolated let budgets: AccountLaneBudgets

    public init(clientID: UUID, open: @escaping AccountStreamOpener) {
        self.init(clientID: clientID, timeout: .seconds(20), open: open)
    }

    init(clientID: UUID, timeout: Duration, open: @escaping AccountStreamOpener) {
        self.clientID = clientID
        self.timeout = timeout
        self.open = open
        openSession = open
        openTerminal = { _ in try await open() }
        budgets = AccountLaneBudgets()
    }

    /// Over relay lanes.
    public init(connection: AccountRelayConnection, server: AccountLayout.Server,
                endpointKey: CloudflareRelayEndpointKey) throws {
        clientID = try CloudflareCompanionTransport.connectionID(for: endpointKey.endpointID)
        let timeout = Duration.seconds(20)
        self.timeout = timeout
        open = { try await connection.openLane(to: server, use: .request, slotWait: timeout) }
        openSession = { try await connection.openLane(to: server, use: .session, slotWait: timeout) }
        openTerminal = { try await connection.openLane(to: server, use: .session, slotWait: $0) }
        budgets = connection.budgets(for: server.id)
    }

    /// False for a server too old for account features.
    public func isSupported() async throws -> Bool {
        if supported { return true }
        let name = Data(Self.capability.utf8)
        supported = try await exchange { frames in
            try await frames.send(AccountWire.Request.capabilities, name)
            do { return try await frames.reply(AccountWire.Reply.capabilities) == name }
            // Any other refusal is a server that cannot answer just now, not an old one.
            catch AccountError.refused(AccountWire.incompatibleCapability) { return false }
        }
        return supported
    }

    public func sessions() async throws -> [AccountSession] {
        struct Page: Decodable {
            let sessions: [AccountSession]
            let more: Bool
        }
        return try await exchange { frames in
            var result: [AccountSession] = []
            var cursor = Data()
            for _ in 0..<Self.maximumSessionPages {
                try await frames.send(AccountWire.Request.sessionDetails, cursor)
                let page = try AccountWire.decode(Page.self,
                                                  from: await frames.reply(AccountWire.Reply.sessionDetails))
                result += page.sessions
                guard page.more else { return result }
                guard let last = page.sessions.last.flatMap({ UUID(uuidString: $0.id) }) else {
                    throw RemoteError.invalidResponse
                }
                cursor = NativeTerminalWire.uuidBytes(last)
            }
            throw RemoteError.messageTooLarge
        }
    }

    /// Starts a session and returns its id.
    public func launch(_ request: AccountLaunchRequest) async throws -> UUID {
        do {
            try await start(request, history: request.history)
        } catch AccountError.refused(let message)
                    where request.history != nil && message == "Invalid terminal launch settings" {
            // An older server refuses a setting it does not know, before it starts anything.
            try await start(request, history: nil)
        }
        return request.sessionID
    }

    private func start(_ request: AccountLaunchRequest, history: String?) async throws {
        struct Options: Encodable {
            let shell: String?
            let cwd: String?
            let arguments: [String]?
            let columns, rows, cellWidth, cellHeight: UInt16
            let environment: [String: String]?
            let history: String?
        }
        let options = try JSONEncoder().encode(Options(
            shell: request.shell, cwd: request.directory, arguments: request.arguments,
            columns: request.columns, rows: request.rows, cellWidth: request.cellWidth,
            cellHeight: request.cellHeight, environment: request.environment, history: history))
        let payload = identity(request.sessionID) + options
        try await exchange { frames in
            try await frames.send(AccountWire.Request.checkpointLaunch, payload)
            _ = try await frames.reply(AccountWire.Reply.ready)
            _ = try await frames.reply(AccountWire.Reply.control)
            // The server keeps the session and this device keeps control of it.
            try await frames.send(AccountWire.Request.detach)
            while let frame = try await frames.next(), frame.kind != AccountWire.Reply.end {}
        }
    }

    /// Stops a session, taking control of it first.
    public func stop(session: UUID) async throws {
        var controller = try await queryControl(session)
        if controller.owner != clientID { controller = try await takeControl(session) }
        let payload = identity(session) + NativeTerminalWire.expectedController(controller)
        try await exchange { frames in
            try await frames.send(AccountWire.Request.stopSession, payload)
            while let frame = try await frames.next() {
                guard frame.kind == AccountWire.Reply.end else { continue }
                let reason = String(decoding: frame.payload, as: UTF8.self)
                // Success and refusal are both an END; only its words tell them apart.
                guard reason == "Terminal session stopped" else { throw AccountError.refused(reason) }
                return
            }
            throw RemoteError.disconnected
        }
    }

    private func queryControl(_ session: UUID) async throws -> NativeTerminalWire.Controller {
        let payload = identity(session)
        return try await exchange { frames in
            try await frames.send(AccountWire.Request.queryControl, payload)
            return try NativeTerminalWire.controller(await frames.reply(AccountWire.Reply.control))
        }
    }

    private func takeControl(_ session: UUID) async throws -> NativeTerminalWire.Controller {
        let clientID = clientID
        let timeout = timeout
        return try await withTerminalOwner(open) { owner in
            let attachment = try await owner.attach(sessionID: session)
            if let sequence = attachment.checkpointSequence { try await owner.acknowledgeCheckpoint(sequence) }
            try await owner.setControl(true)
            return try await Self.deadline(timeout) {
                while true {
                    switch try await owner.nextEvent() {
                    case .control(let controller, let rejected):
                        if rejected { throw RemoteError.controlDenied }
                        if controller.owner == clientID { return controller }
                    case .output, .geometry:
                        continue
                    }
                }
            }
        }
    }

    /// One connection, driven with the existing typed owner; attach it yourself.
    public func withTerminalOwner<Output: Sendable>(
        _ use: @escaping @Sendable (NativeRelayTerminalOwner) async throws -> Output
    ) async throws -> Output {
        try await withTerminalOwner(openSession, use)
    }

    private func withTerminalOwner<Output: Sendable>(
        _ open: AccountStreamOpener,
        _ use: @escaping @Sendable (NativeRelayTerminalOwner) async throws -> Output
    ) async throws -> Output {
        let stream = try await open()
        let owner = NativeRelayTerminalOwner(incoming: stream.incoming, clientID: clientID,
                                             send: { try await stream.send($0) })
        do {
            let output = try await use(owner)
            await stream.close()
            return output
        } catch {
            await stream.close()
            throw error
        }
    }

    /// A terminal that reattaches, and replays, after the connection drops.
    public nonisolated func terminal(session: UUID) -> AccountTerminal {
        AccountTerminal(clientID: clientID, session: session, open: openTerminal)
    }

    /// The server's conversations, over the existing conversation protocol.
    public nonisolated func conversations() -> RelayServerLink {
        let open = openSession
        return RelayServerLink(open: { use in
            let stream = try await open()
            do {
                try await use(stream)
                await stream.close()
            } catch {
                await stream.close()
                throw error
            }
        })
    }

    /// The server's key, or with `generation` the one it held for that generation, which opens a
    /// copy not yet sealed again after a rotation. nil when the server has no such key.
    public func layoutKey(generation: UInt32? = nil) async throws -> AccountLayoutKey? {
        struct Held: Decodable { let previous: [AccountLayoutKey]? }
        return try await exchange { frames in
            try await frames.send(AccountWire.Request.getLayoutKey)
            let reply = try await frames.reply(AccountWire.Reply.layoutKey)
            guard let current = try Self.layoutKey(from: reply) else { return nil }
            guard let generation, generation != current.generation else { return current }
            return try AccountWire.decode(Held.self, from: reply).previous?.first { $0.generation == generation }
        }
    }

    private static func layoutKey(from payload: Data) throws -> AccountLayoutKey? {
        try AccountWire.refusing(payload)
        let object = try AccountWire.decode([String: AccountLayoutValue].self, from: payload)
        return object.isEmpty ? nil : try AccountWire.decode(AccountLayoutKey.self, from: payload)
    }

    /// Returns the account's current key only when this server implements the encrypted browser
    /// mailbox protocol. Older servers remain usable for browsing but cannot share sign-ins.
    public func browserLayoutKey() async throws -> AccountLayoutKey {
        struct Reply: Decodable { let browserMailboxVersion: Int? }
        return try await exchange { frames in
            try await frames.send(AccountWire.Request.getLayoutKey)
            let data = try await frames.reply(AccountWire.Reply.layoutKey)
            guard try AccountWire.decode(Reply.self, from: data).browserMailboxVersion == 1 else {
                throw AccountError.refused("This server does not support browser sign-in sharing.")
            }
            guard let key = try Self.layoutKey(from: data) else {
                throw AccountError.refused("This server has no account layout key.")
            }
            return key
        }
    }

    /// Tells the server so it can tell its other clients.
    public func layoutChanged(revision: Int64) async throws {
        guard revision >= 0 else { throw RemoteError.invalidMessage }
        var value = UInt64(revision).bigEndian
        let payload = withUnsafeBytes(of: &value) { Data($0) }
        let name = Data(Self.capability.utf8)
        try await exchange { frames in
            try await frames.send(AccountWire.Request.layoutChanged, payload)
            // There is no reply to it, so this one proves it arrived before the connection closes.
            try await frames.send(AccountWire.Request.capabilities, name)
            _ = try await frames.reply(AccountWire.Reply.capabilities)
        }
    }

    /// Revisions the server announces. Reconnects by itself until the stream is dropped.
    public nonisolated func layoutChanges() -> AsyncStream<Int64> {
        let open = openSession
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                var attempt = 0
                while !Task.isCancelled {
                    do {
                        let stream = try await open()
                        do {
                            try await Self.watch(AccountFrames(stream), opened: { attempt = 0 }) {
                                continuation.yield($0)
                            }
                            await stream.close()
                        } catch {
                            await stream.close()
                            throw error
                        }
                    } catch AccountError.refused(AccountWire.incompatibleCapability) {
                        // A server too old for this never announces anything.
                        break
                    } catch {
                        // Any other failure is the connection's, and is what the retry is for.
                    }
                    attempt += 1
                    do { try await Task.sleep(for: .seconds(min(1 << min(attempt, 5), 30))) } catch { break }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static func watch(_ frames: AccountFrames, opened: () -> Void,
                              _ announce: (Int64) -> Void) async throws {
        try await frames.send(AccountWire.Request.capabilities, Data(capability.utf8))
        _ = try await frames.reply(AccountWire.Reply.capabilities)
        opened()
        while let frame = try await frames.next() {
            if frame.kind == AccountWire.Reply.end {
                throw RemoteError.disconnected
            }
            guard frame.kind == AccountWire.Reply.layoutChanged, frame.payload.count == 8 else { continue }
            announce(Int64(clamping: NativeTerminalWire.integer(frame.payload)))
        }
    }

    public func openTunnel(host: String, port: UInt16) async throws -> AccountTunnel {
        try await budgets.tunnels.open(host: host, port: port, timeout: timeout, lane: openSession)
    }

    /// Bytes the server has taken and the whole size. It starts again from 0 when a dropped
    /// upload is sent again.
    public typealias UploadProgress = @Sendable (_ sent: Int64, _ total: Int64) -> Void

    /// Puts an image where a shell or agent on the server can read it, and returns its path there.
    /// `session` is the terminal it is for, which this device has to be allowed to control, and
    /// `conversation` the conversation that will refer to it.
    public func uploadImage(_ data: Data, session: UUID? = nil, conversation: String? = nil,
                            progress: UploadProgress? = nil) async throws -> String {
        guard !data.isEmpty, data.count <= Self.maximumImageSize else { throw RemoteError.messageTooLarge }
        let size = data.count
        return try await upload(AccountUpload(kind: "image", name: nil, session: session,
                                              conversation: conversation, size: size) { offset, count in
            Data(data.dropFirst(offset).prefix(count))
        }, progress: progress)
    }

    /// The same for any file, read from disk a piece at a time. `name` is what the server bases
    /// the file's name on.
    public func uploadFile(_ url: URL, name: String, conversation: String? = nil,
                           progress: UploadProgress? = nil) async throws -> String {
        let file = try AccountFile(url)
        let size = try file.size()
        guard size <= Self.maximumFileSize else { throw RemoteError.messageTooLarge }
        return try await upload(AccountUpload(kind: "file", name: name, session: nil,
                                              conversation: conversation, size: size) { offset, count in
            try file.read(at: offset, count: count)
        }, progress: progress)
    }

    /// At most two uploads to a server hold a lane; the rest wait. One whose connection drops is
    /// sent again from the start, under a new id.
    private func upload(_ upload: AccountUpload, progress: UploadProgress?) async throws -> String {
        let ticket = UUID()
        try await budgets.uploads.acquire(ticket)
        do {
            let path = try await sendUntilDone(upload, progress: progress)
            await budgets.uploads.release(ticket)
            return path
        } catch {
            await budgets.uploads.release(ticket)
            throw error
        }
    }

    private func sendUntilDone(_ upload: AccountUpload, progress: UploadProgress?) async throws -> String {
        var drops = 0
        var fullSince: ContinuousClock.Instant?
        // One for every attempt, so that a server which already has the whole of it says where.
        let id = UUID().uuidString.lowercased()
        while true {
            var frames: AccountFrames?
            do {
                let opened = AccountFrames(try await open())
                frames = opened
                let path = try await send(upload, id: id, over: opened, progress: progress)
                await opened.stream.close()
                return path
            } catch {
                await frames?.stream.close()
                switch error {
                case AccountError.refused(AccountWire.capacityRefusal), AccountError.tooManyConnections:
                    let since = fullSince ?? .now
                    fullSince = since
                    guard since.duration(to: .now) < timeout else { throw AccountError.tooManyConnections }
                    try await Task.sleep(for: Self.capacityRetry)
                case RemoteError.disconnected, RemoteError.offline, RemoteError.timedOut:
                    drops += 1
                    guard drops < Self.uploadAttempts else { throw error }
                    try await Task.sleep(for: .seconds(drops))
                default:
                    throw error
                }
            }
        }
    }

    /// Sends the pieces over one connection. A server that says how many it takes at once is kept
    /// that many ahead; any other is sent one at a time. Each answer has its own deadline, and
    /// only answered pieces count as progress.
    private func send(_ upload: AccountUpload, id: String, over frames: AccountFrames,
                      progress: UploadProgress?) async throws -> String {
        struct Piece: Encodable {
            /// Left out, not null, when there is none.
            let session: String?
            let conversation: String?
            let kind: String
            let name: String?
            let upload: String
            let index: Int
            let total: Int
            let offset: Int
            let data: String
            let last: Bool
        }
        struct Answer: Decodable {
            let received: Int?
            let path: String?
            let window: Int?
        }
        var index = 0
        var offset = 0
        var window = 1
        var pipelining = false
        /// Where each unanswered piece ends.
        var unanswered: [Int] = []
        var allSent = false
        progress?(0, Int64(upload.size))
        while true {
            while !allSent, unanswered.count < window {
                try Task.checkCancellation()
                let bytes = try upload.read(offset, min(Self.uploadPiece, upload.size - offset))
                let end = offset + bytes.count
                // A file that shrank while it was being read would never reach its size.
                guard !bytes.isEmpty || upload.size == 0 else { throw RemoteError.invalidMessage }
                let last = end == upload.size
                let payload = try JSONEncoder().encode(Piece(
                    session: upload.session?.uuidString.lowercased(), conversation: upload.conversation,
                    kind: upload.kind, name: upload.name, upload: id, index: index, total: upload.size,
                    offset: offset, data: bytes.base64URL, last: last))
                try await Self.deadline(timeout, onExpiry: { await frames.stream.close() }) {
                    try await frames.send(AccountWire.Request.putImage, payload)
                }
                unanswered.append(end)
                offset = end
                index += 1
                allSent = last
            }
            let reply = try await Self.deadline(timeout, onExpiry: { await frames.stream.close() }) {
                try await frames.reply(AccountWire.Reply.image)
            }
            try AccountWire.refusing(reply)
            let answer = try AccountWire.decode(Answer.self, from: reply)
            // A path ends it: the last piece's answer, or a server that kept an earlier attempt.
            if let path = answer.path {
                guard !path.isEmpty else { throw RemoteError.invalidResponse }
                progress?(Int64(upload.size), Int64(upload.size))
                return path
            }
            guard !unanswered.isEmpty, answer.received == unanswered.removeFirst(),
                  !(allSent && unanswered.isEmpty) else { throw RemoteError.invalidResponse }
            progress?(Int64(answer.received ?? 0), Int64(upload.size))
            if let granted = answer.window, granted > 1, !pipelining {
                pipelining = true
                window = min(granted, Self.maximumUploadWindow)
                (frames.stream as? RelayLane)?.pipeline()
            }
        }
    }

    /// `within` has the server refuse a file that is not inside that folder once it has followed
    /// every link, which is how a page is kept to its own folder.
    public func readFile(path: String, offset: Int64, length: Int,
                         within: String? = nil) async throws -> AccountFileChunk {
        guard offset >= 0, (1...Self.maximumReadLength).contains(length) else { throw RemoteError.invalidMessage }
        let payload = try JSONEncoder().encode(AccountFileReader.Query(
            path: path, within: within, offset: offset, length: length))
        return try await exchange { frames in
            try await frames.send(AccountWire.Request.readFile, payload)
            let reply = try await frames.reply(AccountWire.Reply.file)
            let chunk = try Self.chunk(from: reply, at: offset)
            guard chunk.data.count <= length else { throw RemoteError.invalidResponse }
            return chunk
        }
    }

    /// A whole file in parts, over one connection. Use this for anything that may be more than one
    /// part long. Stopping early, or cancelling, closes the connection.
    public nonisolated func fileContents(
        path: String, within: String? = nil
    ) -> AsyncThrowingStream<AccountFileChunk, Error> {
        let reader = AccountFileReader(path: path, within: within, timeout: timeout, open: open)
        return AsyncThrowingStream(unfolding: {
            try await withTaskCancellationHandler {
                try await reader.next()
            } onCancel: {
                Task { await reader.close() }
            }
        })
    }

    static func chunk(from reply: Data, at offset: Int64) throws -> AccountFileChunk {
        struct Answer: Decodable {
            let size: Int64
            let offset: Int64
            let data: String
            let version: String?
        }
        try AccountWire.refusing(reply)
        let answer = try AccountWire.decode(Answer.self, from: reply)
        guard answer.offset == offset, let data = Data(base64URL: answer.data) else {
            throw RemoteError.invalidResponse
        }
        return AccountFileChunk(size: answer.size, offset: answer.offset, data: data, version: answer.version)
    }

    private func identity(_ session: UUID) -> Data {
        NativeTerminalWire.uuidBytes(session) + NativeTerminalWire.uuidBytes(clientID)
    }

    /// One request's own connection, closed however it ends. A server that has no room for it
    /// handled nothing, so it is asked again until the deadline.
    func exchange<Output: Sendable>(
        _ use: @escaping @Sendable (AccountFrames) async throws -> Output
    ) async throws -> Output {
        let open = open
        let full = OSAllocatedUnfairLock(initialState: false)
        do {
            return try await Self.deadline(timeout) {
                while true {
                    let frames = AccountFrames(try await open())
                    do {
                        let output = try await withTaskCancellationHandler {
                            try await use(frames)
                        } onCancel: {
                            Task { await frames.stream.close() }
                        }
                        await frames.stream.close()
                        return output
                    } catch AccountError.refused(AccountWire.capacityRefusal) {
                        await frames.stream.close()
                        full.withLock { $0 = true }
                        try await Task.sleep(for: Self.capacityRetry)
                    } catch {
                        await frames.stream.close()
                        throw error
                    }
                }
            }
        } catch RemoteError.timedOut where full.withLock({ $0 }) {
            throw AccountError.tooManyConnections
        }
    }

    /// Fails with `timedOut`. `onExpiry` must end whatever the work is waiting on.
    static func deadline<Output: Sendable>(
        _ limit: Duration, onExpiry: @escaping @Sendable () async -> Void = {},
        _ work: @escaping @Sendable () async throws -> Output
    ) async throws -> Output {
        try await withThrowingTaskGroup(of: Output.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(for: limit)
                await onExpiry()
                throw RemoteError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw RemoteError.disconnected }
            return first
        }
    }
}
