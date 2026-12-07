import Foundation

/// Typed operations on one authenticated Rust owner stream. An attachment
/// starts as a viewer. Taking or releasing control is an explicit request.
public actor NativeRelayTerminalOwner {
    public struct Attachment: Sendable {
        public let shellPID: UInt32
        public let controller: NativeTerminalWire.Controller
        public let checkpoint: Data?
        public let checkpointSequence: UInt64?
    }

    public enum Event: Sendable {
        case output(Data)
        case geometry(columns: UInt16, rows: UInt16)
        case control(NativeTerminalWire.Controller, rejected: Bool)
    }

    private enum Request: UInt8 {
        case input = 3, resize = 4, view = 6, takeControl = 7, releaseControl = 8
        case checkpointView = 12, checkpointApplied = 13, sequencedView = 18, sessions = 20
    }

    private let sendBytes: @Sendable (Data) async throws -> Void
    public nonisolated let clientID: UUID
    private let reader: Reader
    private var reading = false
    private var controller: NativeTerminalWire.Controller?
    private var checkpointMode = false
    private var supportsSequencedView = false
    private var usesSequencedView = false
    private var lastOutputSequence: UInt64?
    private var outstandingCheckpoint: UInt64?
    private var streamFailure: (any Error)?
    private var attemptedAttachment = false

    init(channel: RelayTerminalByteChannel, clientID: UUID) {
        self.init(incoming: channel.incoming, clientID: clientID, send: channel.send)
    }

    init(incoming: AsyncThrowingStream<Data, Error>, clientID: UUID,
         send: @escaping @Sendable (Data) async throws -> Void) {
        sendBytes = send
        self.clientID = clientID
        reader = Reader(incoming)
    }

    public func sessions() async throws -> [UUID] {
        guard !attemptedAttachment, !reading else { throw RemoteError.invalidMessage }
        reading = true
        defer { reading = false }
        // The all-zero cursor is before every valid session ID. Old owners answer with the
        // regular first page, and new owners can advertise the sequenced viewer contract.
        var cursor = Data(count: 16)
        var result: [UUID] = []
        for page in 0..<32 {
            try await send(.sessions, cursor)
            let (kind, payload) = try await readFrame()
            guard kind == 0x8a, let flags = payload.first, flags <= (page == 0 ? 3 : 1),
                  (payload.count - 1).isMultiple(of: 16), payload.count <= 1 + 128 * 16
            else { throw RemoteError.invalidMessage }
            if page == 0 { supportsSequencedView = flags & 2 != 0 }
            for offset in stride(from: 1, to: payload.count, by: 16) {
                let id = Data(payload.dropFirst(offset).prefix(16))
                guard id.contains(where: { $0 != 0 }), cursor.lexicographicallyPrecedes(id) else {
                    throw RemoteError.invalidMessage
                }
                cursor = id
                result.append(NativeTerminalWire.uuid(id))
            }
            if flags & 1 == 0 { return result }
            guard payload.count > 1 else { throw RemoteError.invalidMessage }
        }
        throw RemoteError.messageTooLarge
    }

    public func attach(sessionID: UUID, checkpoint: Bool = true) async throws -> Attachment {
        guard !attemptedAttachment, !reading else { throw RemoteError.invalidMessage }
        reading = true
        attemptedAttachment = true
        defer { reading = false }
        let ids = NativeTerminalWire.uuidBytes(sessionID) + NativeTerminalWire.uuidBytes(clientID)
        usesSequencedView = checkpoint && supportsSequencedView
        let request: Request = usesSequencedView ? .sequencedView : .checkpointView
        try await send(checkpoint ? request : .view, ids)
        let (kind, identity) = try await readFrame()
        guard kind == 0x81, identity.count == (checkpoint ? 9 : 8),
              !checkpoint || identity.last == 1 || identity.last == 3 else { throw RemoteError.invalidMessage }
        let shellPID = UInt32(NativeTerminalWire.integer(identity.dropFirst(4).prefix(4)))
        guard shellPID > 1 else { throw RemoteError.invalidMessage }
        let (controlKind, control) = try await readFrame()
        guard controlKind == 0x84 else { throw RemoteError.invalidMessage }
        let selected = try NativeTerminalWire.controller(control)
        if checkpoint {
            let (snapshotKind, snapshot) = try await readFrame()
            guard snapshotKind == 0x86, snapshot.count == 12 else { throw RemoteError.invalidMessage }
            let sequence = NativeTerminalWire.integer(snapshot.prefix(8))
            let size = Int(NativeTerminalWire.integer(snapshot.suffix(4)))
            guard (1...CheckpointAssembler.maximumCheckpointBytes).contains(size) else {
                throw RemoteError.messageTooLarge
            }
            var contents = Data()
            contents.reserveCapacity(size)
            while contents.count < size {
                let (chunkKind, bytes) = try await readFrame()
                guard chunkKind == 0x87, !bytes.isEmpty, bytes.count <= size - contents.count
                else { throw RemoteError.invalidMessage }
                contents.append(bytes)
            }
            outstandingCheckpoint = sequence
            checkpointMode = true
            if usesSequencedView { lastOutputSequence = sequence }
            controller = selected
            return Attachment(shellPID: shellPID, controller: selected, checkpoint: contents,
                              checkpointSequence: sequence)
        }
        controller = selected
        return Attachment(shellPID: shellPID, controller: selected, checkpoint: nil, checkpointSequence: nil)
    }

    /// The owner fences input until the pane applies the checkpoint successfully.
    public func acknowledgeCheckpoint(_ sequence: UInt64) async throws {
        if let streamFailure { throw streamFailure }
        guard outstandingCheckpoint == sequence else { throw RemoteError.invalidMessage }
        var value = sequence.bigEndian
        do {
            try await send(.checkpointApplied, withUnsafeBytes(of: &value) { Data($0) })
        } catch {
            try Task.checkCancellation()
            throw streamFailure ?? RemoteError.disconnected
        }
        if let streamFailure { throw streamFailure }
        outstandingCheckpoint = nil
    }

    public func setControl(_ take: Bool, observed: NativeTerminalWire.Controller? = nil) async throws {
        guard let controller, outstandingCheckpoint == nil else { throw RemoteError.controlDenied }
        if let observed, observed != controller { throw RemoteError.controlDenied }
        try await send(take ? .takeControl : .releaseControl, NativeTerminalWire.expectedController(controller))
    }

    public func sendInput(_ input: Data) async throws {
        guard controller?.owner == clientID, controller?.ownerConnected == true, outstandingCheckpoint == nil else { throw RemoteError.controlDenied }
        guard !input.isEmpty else { return }
        try await send(.input, input)
    }

    public func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) async throws {
        guard controller?.owner == clientID, controller?.ownerConnected == true, outstandingCheckpoint == nil else { throw RemoteError.controlDenied }
        var dimensions = [columns.bigEndian, rows.bigEndian]
        if checkpointMode { dimensions += [cellWidth.bigEndian, cellHeight.bigEndian] }
        try await send(.resize, dimensions.withUnsafeMutableBytes { Data($0) })
    }

    public func nextEvent() async throws -> Event {
        guard !reading, attemptedAttachment else { throw RemoteError.invalidMessage }
        if let streamFailure { throw streamFailure }
        reading = true
        defer { reading = false }
        let (kind, payload) = try await readFrame()
        switch kind {
        case 0x82 where lastOutputSequence == nil && !payload.isEmpty: return .output(payload)
        case 0x88 where lastOutputSequence == nil && [4, 8].contains(payload.count):
            return Self.geometry(payload)
        case 0x8a where lastOutputSequence != nil && payload.count > 8:
            try consumeSequence(payload)
            return .output(Data(payload.dropFirst(8)))
        case 0x8b where lastOutputSequence != nil && payload.count == 16:
            try consumeSequence(payload)
            return Self.geometry(Data(payload.dropFirst(8)))
        case 0x84, 0x85:
            do {
                let state = try NativeTerminalWire.controller(payload)
                controller = state
                return .control(state, rejected: kind == 0x85)
            } catch {
                throw stopReading(error)
            }
        default: throw stopReading(RemoteError.invalidMessage)
        }
    }

    private static func geometry(_ bytes: Data) -> Event {
        .geometry(columns: UInt16(NativeTerminalWire.integer(bytes.prefix(2))),
                  rows: UInt16(NativeTerminalWire.integer(bytes.dropFirst(2).prefix(2))))
    }

    private func consumeSequence(_ payload: Data) throws {
        let next = NativeTerminalWire.integer(payload.prefix(8))
        guard let previous = lastOutputSequence, next > previous else {
            throw stopReading(RemoteError.invalidMessage)
        }
        guard next - previous == 1 else { throw stopReading(RemoteError.terminalOutputBehind) }
        lastOutputSequence = next
    }

    private func send(_ request: Request, _ payload: Data) async throws {
        try await sendBytes(NativeTerminalWire.frame(request.rawValue, payload: payload))
    }

    private func readFrame() async throws -> (UInt8, Data) {
        do {
            let frame = try await reader.read()
            if frame.0 == 0x83 { throw RemoteError.disconnected }
            if usesSequencedView, frame.0 == 0x91, frame.1.isEmpty { throw RemoteError.terminalOutputBehind }
            return frame
        } catch {
            throw stopReading(error)
        }
    }

    private func stopReading(_ error: any Error) -> any Error {
        if let streamFailure { return streamFailure }
        streamFailure = error
        controller = nil
        outstandingCheckpoint = nil
        return error
    }

    // The owner admits one reader operation at a time. Its isolation guard
    // remains set across awaits, including while the older iterator API runs.
    private final class Reader: @unchecked Sendable {
        private var stream: AsyncThrowingStream<Data, Error>.Iterator
        var unread = Data()

        init(_ input: AsyncThrowingStream<Data, Error>) { stream = input.makeAsyncIterator() }

        func read() async throws -> (UInt8, Data) {
            try await fill(5)
            let header = try NativeTerminalWire.frameHeader(Data(unread.prefix(5)))
            try await fill(5 + header.length)
            let payload = Data(unread.dropFirst(5).prefix(header.length))
            unread.removeFirst(5 + header.length)
            return (header.kind, payload)
        }

        private func fill(_ count: Int) async throws {
            while unread.count < count {
                guard let record = try await stream.next() else { throw RemoteError.disconnected }
                unread.append(record)
            }
        }
    }
}
