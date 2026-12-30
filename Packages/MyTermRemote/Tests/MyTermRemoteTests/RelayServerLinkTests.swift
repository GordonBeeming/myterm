import Foundation
import os
import Testing
@testable import MyTermRemote

/// An in-memory relay connection: records what the client writes and lets the test play the server.
private final class FakeRelayStream: RelayServerByteStream, Sendable {
    let incoming: AsyncThrowingStream<Data, Error>
    private let writer: AsyncThrowingStream<Data, Error>.Continuation
    private let written = OSAllocatedUnfairLock(initialState: Data())
    private let chunk: Int
    private let onSend: @Sendable (FakeRelayStream, UInt8) -> Void

    init(chunk: Int = .max, onSend: @escaping @Sendable (FakeRelayStream, UInt8) -> Void = { _, _ in }) {
        (incoming, writer) = AsyncThrowingStream.makeStream(of: Data.self)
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

private final class FakeServer: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [FakeRelayStream]())
    private let make: @Sendable () -> FakeRelayStream

    init(_ make: @escaping @Sendable () -> FakeRelayStream = { FakeRelayStream() }) { self.make = make }

    var opener: RelayServerOpener {
        { use in
            let stream = self.make()
            self.state.withLock { $0.append(stream) }
            defer { stream.end() }
            try await use(stream)
        }
    }

    var streams: [FakeRelayStream] { state.withLock { $0 } }
}

private let clientID = UUID()

/// A server that answers a session list and attaches without a checkpoint.
private func terminalServer(sessionID: UUID, chunk: Int = .max) -> FakeServer {
    FakeServer {
        FakeRelayStream(chunk: chunk) { stream, kind in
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

private actor EventLog {
    private(set) var frames: [RelayConversationFrame] = []
    private(set) var connects = 0
    private(set) var disconnects = 0

    func record(_ event: RelayConversationEvent) {
        switch event {
        case .connected: connects += 1
        case .disconnected: disconnects += 1
        case .frame(let frame): frames.append(frame)
        }
    }
}

private func follow(_ link: RelayServerLink) -> EventLog {
    let log = EventLog()
    Task {
        for await event in link.conversationEvents { await log.record(event) }
    }
    return log
}

private func eventually(_ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while try await !condition() {
        try #require(ContinuousClock.now < deadline, "condition not met in time")
        try await Task.sleep(for: .milliseconds(5))
    }
}

@Test
func relayFramesReachTheirOwnConsumerAndUnknownKindsAreIgnored() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    try await link.withTerminal(clientID: clientID) { owner in
        let listed = try await owner.sessions()
        #expect(listed == [sessionID])
        _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
        let stream = try #require(server.streams.first)
        for kind in RelayConversationFrame.replyKinds { stream.reply(kind, Data([kind])) }
        stream.reply(0x70, Data([1]))
        stream.reply(0x82, Data("hello".utf8))
        // A record that cuts a frame in two is still one frame.
        let split = try NativeTerminalWire.frame(0x82, payload: Data("world".utf8))
        stream.yield(Data(split.prefix(3)))
        stream.yield(Data(split.dropFirst(3)))
        for expected in ["hello", "world"] {
            guard case .output(let bytes) = try await owner.nextEvent() else {
                Issue.record("expected terminal output")
                return
            }
            #expect(bytes == Data(expected.utf8))
        }
    }
    try await eventually { await log.frames.count == RelayConversationFrame.replyKinds.count }
    #expect(await log.frames.map(\.kind) == Array(RelayConversationFrame.replyKinds))
    #expect(await link.ignoredFrameCount == 1)
    await link.close()
}

@Test
func interleavedRelayWritesNeverSplitAFrame() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID, chunk: 3)
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    try await link.withTerminal(clientID: clientID) { owner in
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    try await link.sendConversation(RelayConversationFrame(
                        kind: 31, payload: Data(repeating: UInt8(index), count: 64)))
                }
            }
            group.addTask { _ = try await owner.sessions() }
            try await group.waitForAll()
        }
    }
    let requests = try #require(server.streams.first).requests()
    let messages = requests.filter { $0.first == 31 }
    #expect(messages.count == 20)
    #expect(messages.allSatisfy { frame in
        frame.count == 69 && Set(frame.dropFirst(5)).count == 1
    })
    #expect(requests.contains { $0.first == 20 })
    await link.close()
}

@Test
func closingATerminalLeavesTheConversationOnTheSameConnection() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    for _ in 0..<2 {
        try await link.withTerminal(clientID: clientID) { owner in
            let listed = try await owner.sessions()
            #expect(listed == [sessionID])
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
        }
    }
    let stream = try #require(server.streams.first)
    stream.reply(0xA3, Data("after".utf8))
    try await eventually { await log.frames.count == 1 }
    #expect(server.streams.count == 1)
    #expect(try stream.requestKinds() == [20, 6, 10, 20, 6, 10])
    #expect(await log.disconnects == 0)
    await link.close()
}

@Test
func aTerminalThatFallsBehindIsDetachedWithoutClosingTheConnection() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener, terminalBacklogLimit: 100)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    await #expect(throws: RemoteError.terminalOutputBehind) {
        try await link.withTerminal(clientID: clientID) { owner in
            _ = try await owner.sessions()
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
            let stream = try #require(server.streams.first)
            for _ in 0..<4 { stream.reply(0x82, Data(repeating: 1, count: 60)) }
            try await eventually { ((try? stream.requestKinds()) ?? []).contains(10) }
            while true { _ = try await owner.nextEvent() }
        }
    }
    try await link.withTerminal(clientID: clientID) { owner in
        let listed = try await owner.sessions()
        #expect(listed == [sessionID])
    }
    #expect(server.streams.count == 1)
    await link.close()
}

@Test
func aLostConnectionIsReportedAndConversationsReconnect() async throws {
    let server = FakeServer()
    let link = RelayServerLink(open: server.opener, reconnectDelay: { _ in .milliseconds(10) })
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }
    server.streams.first?.end()
    try await eventually { await log.connects == 2 }
    #expect(await log.disconnects == 1)

    await link.suspend()
    try await eventually { await log.disconnects == 2 }
    await #expect(throws: RemoteError.disconnected) {
        try await link.sendConversation(RelayConversationFrame(kind: 25, payload: Data()))
    }
    await link.resume()
    try await eventually { await log.connects == 3 }
    await link.close()
}

@Test
func aTerminalWithoutConversationsClosesItsConnectionAsBefore() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    for _ in 0..<2 {
        try await link.withTerminal(clientID: clientID) { owner in
            _ = try await owner.sessions()
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
        }
    }
    #expect(server.streams.count == 2)
    let kinds = try server.streams.first?.requestKinds()
    #expect(kinds == [20, 6])
    await link.close()
}

@Test
func conversationRequestsOutsideTheirRangeAreRefused() async throws {
    let link = RelayServerLink(open: FakeServer().opener)
    await #expect(throws: RemoteError.invalidMessage) {
        try await link.sendConversation(RelayConversationFrame(kind: 64, payload: Data()))
    }
    await link.close()
}

@Test
func theCatalogueRequestCrossesTheRelay() async throws {
    let server = FakeServer()
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    try await link.sendConversation(RelayConversationFrame(kind: 42, payload: Data("{}".utf8)))

    #expect(try server.streams.first?.requestKinds() == [42])
    await link.close()
}

@Test
func aReplyInPartsArrivesWholeAndInOrder() async throws {
    let server = FakeServer()
    let link = RelayServerLink(open: server.opener)
    await link.startConversations()
    try await eventually { server.streams.count == 1 }
    let parts = (0..<3).map { Data(repeating: UInt8($0), count: 40_000) }
    for part in parts { server.streams[0].reply(0xA4, part) }

    var received: [Data] = []
    while received.count < parts.count, let event = await link.conversationQueue.next() {
        if case .frame(let frame) = event, frame.kind == 0xA4 { received.append(frame.payload) }
    }
    #expect(received == parts)
    await link.close()
}

private let hello = RelayConversationFrame(kind: 24, payload: Data("{}".utf8))

private final class TestClock: Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    private let start = ContinuousClock.now
    func advance(_ duration: Duration) { offset.withLock { $0 += duration } }
    var now: ContinuousClock.Instant { start.advanced(by: offset.withLock { $0 }) }
}

@Test
func probeSucceedsOnHelloReply() async throws {
    let server = FakeServer { FakeRelayStream { stream, _ in stream.reply(0xA0) } }
    let support = RelayConversationSupport()
    #expect(try await support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(try server.streams.first?.requestKinds() == [24])
}

@Test
func failedProbeIsRememberedForTenMinutes() async throws {
    // An older server closes the stream on a kind it does not know.
    let server = FakeServer { FakeRelayStream { stream, _ in stream.end() } }
    let clock = TestClock()
    let support = RelayConversationSupport(retryDelays: [], now: { clock.now })
    #expect(try await !support.supportsConversations(server: "a", hello: hello, open: server.opener))
    clock.advance(.seconds(599))
    #expect(try await !support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(server.streams.count == 1)
    clock.advance(.seconds(2))
    #expect(try await !support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(server.streams.count == 2)
}

@Test
func aSilentOrUnreachableServerIsNotRemembered() async throws {
    let silent = FakeServer()
    let support = RelayConversationSupport(timeout: .milliseconds(20))
    await #expect(throws: RemoteError.timedOut) {
        try await support.supportsConversations(server: "a", hello: hello, open: silent.opener)
    }
    await #expect(throws: RemoteError.offline) {
        try await support.supportsConversations(server: "a", hello: hello, open: { _ in throw RemoteError.offline })
    }
    let server = FakeServer { FakeRelayStream { stream, _ in stream.reply(0xA0) } }
    #expect(try await support.supportsConversations(server: "a", hello: hello, open: server.opener))
}

@Test
func oneDroppedProbeStreamDoesNotMarkTheServerAsOld() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeRelayStream { stream, _ in
            if attempt == 1 { stream.end() } else { stream.reply(0xA0) }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.milliseconds(1)])
    #expect(try await support.supportsConversations(server: "a", hello: hello, open: server.opener))
}

private let refusal = Data(#"{"id":"x","code":"unsupported","message":"Restarting"}"#.utf8)

@Test
func probeRetriesWhileTheConversationHostRestarts() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeRelayStream { stream, _ in
            if attempt < 3 { stream.reply(0xA2, refusal) } else { stream.reply(0xA0) }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.milliseconds(1), .milliseconds(1)])
    #expect(try await support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(server.streams.count == 3)
}

@Test
func probeRemembersARefusalOnlyAfterItsRetries() async throws {
    let server = FakeServer { FakeRelayStream { stream, _ in stream.reply(0xA2, refusal) } }
    let support = RelayConversationSupport(retryDelays: [.milliseconds(1), .milliseconds(1)])
    #expect(try await !support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(try await !support.supportsConversations(server: "a", hello: hello, open: server.opener))
    #expect(server.streams.count == 3)
}

/// What the server does when an owner connection closes before a terminal attached.
@Test
func anEndedRequestIsARetryableTerminalFailureOnTheSameConnection() async throws {
    let sessionID = UUID()
    let lists = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeServer {
        FakeRelayStream { stream, kind in
            guard kind == 20 else { return }
            if lists.withLock({ $0 += 1; return $0 }) == 1 {
                stream.reply(0x83, Data("Local terminal request ended. Ask again to continue.".utf8))
            } else {
                stream.reply(0x8a, Data([0]) + NativeTerminalWire.uuidBytes(sessionID))
            }
        }
    }
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    await #expect(throws: RemoteError.disconnected) {
        try await link.withTerminal(clientID: clientID) { try await $0.sessions() }
    }
    #expect(CloudflareRelayTerminal.isRecoverableTransportFailure(RemoteError.disconnected))
    let listed = try await link.withTerminal(clientID: clientID) { try await $0.sessions() }
    #expect(listed == [sessionID])
    #expect(server.streams.count == 1)
    #expect(await log.disconnects == 0)
    await link.close()
}

/// A connection whose first write does not finish until the test lets it.
private final class StuckStream: RelayServerByteStream, Sendable {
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
        if bytes.first == 20 { try reply(0x8a, Data([0]) + NativeTerminalWire.uuidBytes(clientID)) }
        guard count == 1 else { return }
        for await _ in gate {}
        startedWriteWasCancelled.withLock { $0 = Task.isCancelled }
    }

    func release() { opened.finish() }
}

private func request(_ kind: UInt8) -> RelayConversationFrame {
    RelayConversationFrame(kind: kind, payload: Data("{}".utf8))
}

@Test
func aWriteCancelledWhileQueuedIsNeverSent() async throws {
    let stream = StuckStream()
    let link = RelayServerLink(open: { use in try await use(stream) })
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    let first = Task { try await link.sendConversation(request(25)) }
    try await eventually { stream.written == [25] }
    let second = Task { try await link.sendConversation(request(26)) }
    try await Task.sleep(for: .milliseconds(30))
    second.cancel()
    first.cancel()
    try await Task.sleep(for: .milliseconds(30))
    stream.release()

    try await first.value
    await #expect(throws: (any Error).self) { try await second.value }
    #expect(stream.written == [25])
    #expect(!stream.startedWriteWasCancelled.withLock { $0 })
    await link.close()
}

@Test
func aStuckWriteClosesTheConnectionAndAbandonsTheQueue() async throws {
    let stream = StuckStream()
    let link = RelayServerLink(open: { use in try await use(stream) },
                               reconnectDelay: { _ in .seconds(60) }, writeTimeout: .milliseconds(100))
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    let first = Task { try await link.sendConversation(request(25)) }
    try await eventually { stream.written == [25] }
    let second = Task { try await link.sendConversation(request(26)) }

    try await eventually { await log.disconnects == 1 }
    // Both callers finish while the blocked send is still blocked.
    await #expect(throws: (any Error).self) { try await first.value }
    await #expect(throws: (any Error).self) { try await second.value }
    stream.release()
    try await Task.sleep(for: .milliseconds(30))
    #expect(stream.written == [25])
    await link.close()
}

@Test
func aStalledConversationReaderStartsTheChannelAgainInsteadOfGrowing() async throws {
    let server = FakeServer()
    let link = RelayServerLink(open: server.opener, conversationBacklogLimit: 100)
    await link.startConversations()
    try await eventually { server.streams.count == 1 }
    for _ in 0..<10 { server.streams[0].reply(0xA3, Data(repeating: 1, count: 50)) }
    try await Task.sleep(for: .milliseconds(200))

    var seen: [String] = []
    for _ in 0..<3 {
        switch await link.conversationQueue.next() {
        case .connected: seen.append("connected")
        case .disconnected: seen.append("disconnected")
        case .frame: seen.append("frame")
        case nil: seen.append("end")
        }
    }
    #expect(seen == ["disconnected", "connected", "frame"])
    await link.close()
}

@Test
func aLinkNobodyHoldsClosesItsConnection() async throws {
    let finished = OSAllocatedUnfairLock(initialState: false)
    let stream = FakeRelayStream()
    var link: RelayServerLink? = RelayServerLink(open: { use in
        defer { finished.withLock { $0 = true } }
        try await use(stream)
    })
    let queue = link?.conversationQueue
    await link?.startConversations()
    #expect(await queue?.next() != nil)

    link = nil

    try await eventually { finished.withLock { $0 } }
}

@Test
func cancellingAnAttachedTerminalDetachesWithoutDroppingTheConnection() async throws {
    let sessionID = UUID()
    let server = terminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    let attached = Task {
        try await link.withTerminal(clientID: clientID) { owner in
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
            while true { _ = try await owner.nextEvent() }
        }
    }
    try await eventually { try server.streams.first?.requestKinds().contains(6) == true }
    try await Task.sleep(for: .milliseconds(50))
    attached.cancel()
    _ = await attached.result

    try await eventually { try server.streams.first?.requestKinds().contains(10) == true }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await log.disconnects == 0)
    #expect(server.streams.count == 1)
    await link.close()
}

@Test
func aListCancelledBeforeItWasSentDoesNotSwallowTheNextReply() async throws {
    let stream = StuckStream()
    let link = RelayServerLink(open: { use in try await use(stream) })
    let log = follow(link)
    await link.startConversations()
    try await eventually { await log.connects == 1 }

    let blocker = Task { try await link.sendConversation(request(25)) }
    try await eventually { stream.written == [25] }
    let cancelled = Task { try await link.withTerminal(clientID: clientID) { try await $0.sessions() } }
    try await Task.sleep(for: .milliseconds(30))
    cancelled.cancel()
    try await Task.sleep(for: .milliseconds(30))
    stream.release()
    try await blocker.value
    _ = await cancelled.result

    let listed = OSAllocatedUnfairLock<[UUID]?>(initialState: nil)
    let next = Task {
        let sessions = try await link.withTerminal(clientID: clientID) { try await $0.sessions() }
        listed.withLock { $0 = sessions }
    }
    try await eventually { listed.withLock { $0 } == [clientID] }
    next.cancel()
    await link.close()
}

@Test
func resetDuringABackoffConnectsAgain() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let link = RelayServerLink(open: { _ in
        attempts.withLock { $0 += 1 }
        throw RemoteError.offline
    }, reconnectDelay: { _ in .seconds(60) })
    await link.startConversations()
    try await eventually { attempts.withLock { $0 } == 1 }
    try await Task.sleep(for: .milliseconds(30))

    await link.reset()

    try await eventually { attempts.withLock { $0 } == 2 }
    await link.close()
}

@Test(arguments: ["internal", "busy"])
func aHostThatFailsDuringTheProbeIsAskedAgain(code: String) async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeRelayStream { stream, _ in
            if attempt == 1 {
                stream.reply(0xA2, Data(#"{"id":"x","code":"\#(code)","message":"Not now"}"#.utf8))
            } else {
                stream.reply(0xA0)
            }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.milliseconds(1)])
    #expect(try await support.supportsConversations(server: "a", hello: hello, open: server.opener))
}
