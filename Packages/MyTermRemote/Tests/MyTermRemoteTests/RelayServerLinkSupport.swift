import Foundation
import os
import Testing
@testable import MyTermRemote

/// An in-memory relay connection: records what the client writes and lets the test play the server.
final class FakeLinkStream: RelayServerByteStream, Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let writer: AsyncThrowingStream<Data, Error>.Continuation
    private let written = OSAllocatedUnfairLock(initialState: Data())
    private let chunk: Int
    private let onSend: @Sendable (FakeLinkStream, UInt8) -> Void
    /// One element for everything written.
    let sends: AsyncStream<Void>
    private let sent: AsyncStream<Void>.Continuation

    init(chunk: Int = .max, onSend: @escaping @Sendable (FakeLinkStream, UInt8) -> Void = { _, _ in }) {
        (incoming, writer) = AsyncThrowingStream.makeStream(of: Data.self)
        (sends, sent) = AsyncStream.makeStream(of: Void.self)
        self.chunk = chunk
        self.onSend = onSend
    }

    /// Writes in slices with a suspension between each, as a stream that splits records would.
    func send(_ bytes: Data) async throws {
        var offset = bytes.startIndex
        while offset < bytes.endIndex {
            let end = offset + min(chunk, bytes.endIndex - offset)
            let slice = Data(bytes[offset..<end])
            written.withLock { $0.append(slice) }
            offset = end
            await Task.yield()
        }
        onSend(self, bytes.first ?? 0)
        sent.yield()
    }

    func reply(_ kind: UInt8, _ payload: Data = Data()) {
        guard let frame = try? NativeTerminalWire.frame(kind, payload: payload) else { return }
        writer.yield(frame)
    }

    func yield(_ record: Data) { writer.yield(record) }
    func end() { writer.finish() }

    func requests() throws -> [Data] {
        var splitter = RelayFrameSplitter()
        return try splitter.append(written.withLock { $0 })
    }

    func requestKinds() throws -> [UInt8] { try requests().compactMap(\.first) }
}

final class FakeLinkServer: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [FakeLinkStream]())
    private let make: @Sendable () -> FakeLinkStream
    /// One element for every stream opened.
    let opens: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation

    init(_ make: @escaping @Sendable () -> FakeLinkStream = { FakeLinkStream() }) {
        self.make = make
        (opens, opened) = AsyncStream.makeStream(of: Void.self)
    }

    var opener: RelayServerOpener {
        { use in
            let stream = self.make()
            self.state.withLock { $0.append(stream) }
            self.opened.yield()
            defer { stream.end() }
            try await use(stream)
        }
    }

    var streams: [FakeLinkStream] { state.withLock { $0 } }
}

let linkClientID = UUID()

/// A server that answers a session list and attaches without a checkpoint.
func linkTerminalServer(sessionID: UUID, chunk: Int = .max) -> FakeLinkServer {
    FakeLinkServer {
        FakeLinkStream(chunk: chunk) { stream, kind in
            switch kind {
            case 20: stream.reply(0x8a, Data([0]) + NativeTerminalWire.uuidBytes(sessionID))
            case 6:
                stream.reply(0x81, Data([0, 0, 0, 2, 0, 0, 0, 3]))
                stream.reply(0x84, Data(count: 25))
            case 10: stream.reply(0x83, Data("Detached".utf8))
            default: break
            }
        }
    }
}

actor LinkEventLog {
    private(set) var frames: [RelayConversationFrame] = []
    private(set) var connects = 0
    private(set) var disconnects = 0
    /// One element for everything recorded.
    nonisolated let changes: AsyncStream<Void>
    private let changed: AsyncStream<Void>.Continuation

    init() { (changes, changed) = AsyncStream.makeStream(of: Void.self) }

    func record(_ event: RelayConversationEvent) {
        switch event {
        case .connected: connects += 1
        case .disconnected: disconnects += 1
        case .frame(let frame): frames.append(frame)
        }
        changed.yield()
    }
}

func followLink(_ link: RelayServerLink) -> LinkEventLog {
    let log = LinkEventLog()
    Task {
        for await event in link.conversationEvents { await log.record(event) }
    }
    return log
}

let helloFrame = RelayConversationFrame(kind: 24, payload: Data("{}".utf8))

/// A connection whose first write does not finish until the test lets it.
final class StuckStream: RelayServerByteStream, Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let writer: AsyncThrowingStream<Data, Error>.Continuation
    private let gate: AsyncStream<Void>
    private let opened: AsyncStream<Void>.Continuation
    private let kinds = OSAllocatedUnfairLock(initialState: [UInt8]())

    init() {
        (incoming, writer) = AsyncThrowingStream.makeStream(of: Data.self)
        (gate, opened) = AsyncStream.makeStream(of: Void.self)
    }

    var written: [UInt8] { kinds.withLock { $0 } }
    /// Whether the write that had already started was told to stop, which would cut its frame.
    let startedWriteWasCancelled = OSAllocatedUnfairLock(initialState: false)

    func reply(_ kind: UInt8, _ payload: Data) throws {
        writer.yield(try NativeTerminalWire.frame(kind, payload: payload))
    }

    func send(_ bytes: Data) async throws {
        let count = kinds.withLock { $0.append(bytes.first ?? 0); return $0.count }
        if bytes.first == 20 { try reply(0x8a, Data([0]) + NativeTerminalWire.uuidBytes(linkClientID)) }
        guard count == 1 else { return }
        for await _ in gate {}
        startedWriteWasCancelled.withLock { $0 = Task.isCancelled }
    }

    func release() { opened.finish() }
}

func linkRequest(_ kind: UInt8) -> RelayConversationFrame {
    RelayConversationFrame(kind: kind, payload: Data("{}".utf8))
}

/// Returns once the condition holds, looking again each time `changes` says something happened.
/// Changes are buffered, so one made between looking and listening is not missed.
func reached(after changes: AsyncStream<Void>, _ condition: () async throws -> Bool) async throws {
    if try await condition() { return }
    for await _ in changes {
        if try await condition() { return }
    }
    try #require(try await condition(), "the changes ended before the condition held")
}
