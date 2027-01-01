import Foundation
import os
import Testing
@testable import MyTermRemote

@Test(.timeLimit(.minutes(1)))
func relayFramesReachTheirOwnConsumerAndUnknownKindsAreIgnored() async throws {
    let sessionID = UUID()
    let server = linkTerminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    try await link.withTerminal(clientID: linkClientID) { owner in
        let listed = try await owner.sessions()
        #expect(listed == [sessionID])
        _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
        let stream = try #require(server.streams.first)
        for kind in RelayConversationFrame.replyKinds { stream.reply(kind, Data([kind])) }
        stream.reply(0x70, Data([1]))
        stream.reply(0x82, Data("helloFrame".utf8))
        // A record that cuts a frame in two is still one frame.
        let split = try NativeTerminalWire.frame(0x82, payload: Data("world".utf8))
        stream.yield(Data(split.prefix(3)))
        stream.yield(Data(split.dropFirst(3)))
        for expected in ["helloFrame", "world"] {
            guard case .output(let bytes) = try await owner.nextEvent() else {
                Issue.record("expected terminal output")
                return
            }
            #expect(bytes == Data(expected.utf8))
        }
    }
    try await reached(after: log.changes) { await log.frames.count == RelayConversationFrame.replyKinds.count }
    #expect(await log.frames.map(\.kind) == Array(RelayConversationFrame.replyKinds))
    #expect(await link.ignoredFrameCount == 1)
    await link.close()
}

@Test(.timeLimit(.minutes(1)))
func interleavedRelayWritesNeverSplitAFrame() async throws {
    let sessionID = UUID()
    let server = linkTerminalServer(sessionID: sessionID, chunk: 3)
    let link = RelayServerLink(open: server.opener)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    try await link.withTerminal(clientID: linkClientID) { owner in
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

@Test(.timeLimit(.minutes(1)))
func closingATerminalLeavesTheConversationOnTheSameConnection() async throws {
    let sessionID = UUID()
    let server = linkTerminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    for _ in 0..<2 {
        try await link.withTerminal(clientID: linkClientID) { owner in
            let listed = try await owner.sessions()
            #expect(listed == [sessionID])
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
        }
    }
    let stream = try #require(server.streams.first)
    stream.reply(0xA3, Data("after".utf8))
    try await reached(after: log.changes) { await log.frames.count == 1 }
    #expect(server.streams.count == 1)
    #expect(try stream.requestKinds() == [20, 6, 10, 20, 6, 10])
    #expect(await log.disconnects == 0)
    await link.close()
}

@Test(.timeLimit(.minutes(1)))
func aTerminalThatFallsBehindIsDetachedWithoutClosingTheConnection() async throws {
    let sessionID = UUID()
    let server = linkTerminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener, terminalBacklogLimit: 100)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    await #expect(throws: RemoteError.terminalOutputBehind) {
        try await link.withTerminal(clientID: linkClientID) { owner in
            _ = try await owner.sessions()
            _ = try await owner.attach(sessionID: sessionID, checkpoint: false)
            let stream = try #require(server.streams.first)
            for _ in 0..<4 { stream.reply(0x82, Data(repeating: 1, count: 60)) }
            try await reached(after: stream.sends) { try stream.requestKinds().contains(10) }
            while true { _ = try await owner.nextEvent() }
        }
    }
    try await link.withTerminal(clientID: linkClientID) { owner in
        let listed = try await owner.sessions()
        #expect(listed == [sessionID])
    }
    #expect(server.streams.count == 1)
    await link.close()
}

@Test
func aTerminalWithoutConversationsClosesItsConnectionAsBefore() async throws {
    let sessionID = UUID()
    let server = linkTerminalServer(sessionID: sessionID)
    let link = RelayServerLink(open: server.opener)
    for _ in 0..<2 {
        try await link.withTerminal(clientID: linkClientID) { owner in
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
    let link = RelayServerLink(open: FakeLinkServer().opener)
    await #expect(throws: RemoteError.invalidMessage) {
        try await link.sendConversation(RelayConversationFrame(kind: 64, payload: Data()))
    }
    await link.close()
}

@Test(.timeLimit(.minutes(1)))
func theCatalogueRequestCrossesTheRelay() async throws {
    let server = FakeLinkServer()
    let link = RelayServerLink(open: server.opener)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    try await link.sendConversation(RelayConversationFrame(kind: 42, payload: Data("{}".utf8)))

    #expect(try server.streams.first?.requestKinds() == [42])
    await link.close()
}

@Test(.timeLimit(.minutes(1)))
func aReplyInPartsArrivesWholeAndInOrder() async throws {
    let server = FakeLinkServer()
    let link = RelayServerLink(open: server.opener)
    await link.startConversations()
    try await reached(after: server.opens) { server.streams.count == 1 }
    let parts = (0..<3).map { Data(repeating: UInt8($0), count: 40_000) }
    for part in parts { server.streams[0].reply(0xA4, part) }

    var received: [Data] = []
    while received.count < parts.count, let event = await link.conversationQueue.next() {
        if case .frame(let frame) = event, frame.kind == 0xA4 { received.append(frame.payload) }
    }
    #expect(received == parts)
    await link.close()
}

private final class TestClock: Sendable {
    private let offset = OSAllocatedUnfairLock(initialState: Duration.zero)
    private let start = ContinuousClock.now
    func advance(_ duration: Duration) { offset.withLock { $0 += duration } }
    var now: ContinuousClock.Instant { start.advanced(by: offset.withLock { $0 }) }
}

@Test
func probeSucceedsOnHelloReply() async throws {
    let server = FakeLinkServer { FakeLinkStream { stream, _ in stream.reply(0xA0) } }
    let support = RelayConversationSupport()
    #expect(try await support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(try server.streams.first?.requestKinds() == [24])
}

@Test
func failedProbeIsRememberedForTenMinutes() async throws {
    // An older server closes the stream on a kind it does not know.
    let server = FakeLinkServer { FakeLinkStream { stream, _ in stream.end() } }
    let clock = TestClock()
    let support = RelayConversationSupport(retryDelays: [], now: { clock.now })
    #expect(try await !support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    clock.advance(.seconds(599))
    #expect(try await !support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(server.streams.count == 1)
    clock.advance(.seconds(2))
    #expect(try await !support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(server.streams.count == 2)
}

@Test
func oneDroppedProbeStreamDoesNotMarkTheServerAsOld() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeLinkServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeLinkStream { stream, _ in
            if attempt == 1 { stream.end() } else { stream.reply(0xA0) }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.zero])
    #expect(try await support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
}

private let refusal = Data(#"{"id":"x","code":"unsupported","message":"Restarting"}"#.utf8)

@Test
func probeRetriesWhileTheConversationHostRestarts() async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeLinkServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeLinkStream { stream, _ in
            if attempt < 3 { stream.reply(0xA2, refusal) } else { stream.reply(0xA0) }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.zero, .zero])
    #expect(try await support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(server.streams.count == 3)
}

@Test
func probeRemembersARefusalOnlyAfterItsRetries() async throws {
    let server = FakeLinkServer { FakeLinkStream { stream, _ in stream.reply(0xA2, refusal) } }
    let support = RelayConversationSupport(retryDelays: [.zero, .zero])
    #expect(try await !support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(try await !support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
    #expect(server.streams.count == 3)
}

/// What the server does when an owner connection closes before a terminal attached.
@Test(.timeLimit(.minutes(1)))
func anEndedRequestIsARetryableTerminalFailureOnTheSameConnection() async throws {
    let sessionID = UUID()
    let lists = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeLinkServer {
        FakeLinkStream { stream, kind in
            guard kind == 20 else { return }
            if lists.withLock({ $0 += 1; return $0 }) == 1 {
                stream.reply(0x83, Data("Local terminal linkRequest ended. Ask again to continue.".utf8))
            } else {
                stream.reply(0x8a, Data([0]) + NativeTerminalWire.uuidBytes(sessionID))
            }
        }
    }
    let link = RelayServerLink(open: server.opener)
    let log = followLink(link)
    await link.startConversations()
    try await reached(after: log.changes) { await log.connects == 1 }

    await #expect(throws: RemoteError.disconnected) {
        try await link.withTerminal(clientID: linkClientID) { try await $0.sessions() }
    }
    #expect(CloudflareRelayTerminal.isRecoverableTransportFailure(RemoteError.disconnected))
    let listed = try await link.withTerminal(clientID: linkClientID) { try await $0.sessions() }
    #expect(listed == [sessionID])
    #expect(server.streams.count == 1)
    #expect(await log.disconnects == 0)
    await link.close()
}

@Test(.timeLimit(.minutes(1)))
func aLinkNobodyHoldsClosesItsConnection() async throws {
    let (finished, finish) = AsyncStream<Void>.makeStream()
    let stream = FakeLinkStream()
    var link: RelayServerLink? = RelayServerLink(open: { use in
        defer { finish.yield() }
        try await use(stream)
    })
    let queue = link?.conversationQueue
    await link?.startConversations()
    #expect(await queue?.next() != nil)

    link = nil

    var ended = finished.makeAsyncIterator()
    #expect(await ended.next() != nil)
}

@Test(arguments: ["internal", "busy"])
func aHostThatFailsDuringTheProbeIsAskedAgain(code: String) async throws {
    let attempts = OSAllocatedUnfairLock(initialState: 0)
    let server = FakeLinkServer {
        let attempt = attempts.withLock { $0 += 1; return $0 }
        return FakeLinkStream { stream, _ in
            if attempt == 1 {
                stream.reply(0xA2, Data(#"{"id":"x","code":"\#(code)","message":"Not now"}"#.utf8))
            } else {
                stream.reply(0xA0)
            }
        }
    }
    let support = RelayConversationSupport(retryDelays: [.zero])
    #expect(try await support.supportsConversations(server: "a", hello: helloFrame, open: server.opener))
}
