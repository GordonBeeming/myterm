import CryptoKit
import Foundation
import Network
import Testing
@testable import MyTermRemote

/// The payload size of the next binary frame from the client, or nil once it closes.
private func clientFrameSize(on connection: NWConnection) async throws -> Int? {
    while true {
        guard let head = try await read(2, on: connection) else { return nil }
        var size = Int(head[1] & 0x7f)
        if size == 126 {
            guard let extended = try await read(2, on: connection) else { return nil }
            size = Int(extended[0]) << 8 | Int(extended[1])
        }
        guard try await read(4 + size, on: connection) != nil else { return nil }
        if head[0] & 0x0f == 2 { return size }
    }
}

private func read(_ count: Int, on connection: NWConnection) async throws -> [UInt8]? {
    try await withCheckedThrowingContinuation { continuation in
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
            continuation.resume(returning: data.flatMap { $0.count == count ? [UInt8]($0) : nil })
        }
    }
}

private func makeSocket(silenceLimit: Duration) throws -> CloudflareRelaySocket {
    let relay = try RelayEndpoint(#require(URL(string: "https://relay.example.com")))
    return CloudflareRelaySocket(
        client: CloudflareRelayClient(relay: relay),
        account: try CloudflareRelayAccount(id: UUID(), anchor: String(repeating: "a", count: 64)),
        key: CloudflareRelayEndpointKey(), nativeToken: nil, silenceLimit: silenceLimit)
}

private func webSocketTask(_ url: URL) -> URLSessionWebSocketTask {
    CloudflareRelaySocket.makeWebSocketTask(
        session: URLSession(configuration: .ephemeral), request: URLRequest(url: url, timeoutInterval: 5))
}

struct CloudflareRelaySocketOfflineTests {
    /// The state a Mac was left in overnight: TCP said the socket was open and the relay had gone.
    @Test(.timeLimit(.minutes(1)))
    func cloudflareSocketEndsWhenTheRelayGoesSilent() async throws {
        let (listener, url) = try await startSocketServer { connection in
            try await sendUpgrade(on: connection, frame: socketTextFrame(#"{"ready":true}"#))
            await untilClientWrites(on: connection)
        }
        defer { listener.cancel() }
        let socket = try makeSocket(silenceLimit: .seconds(4))
        var events = await socket.listen(on: webSocketTask(url), attempt: UUID()).makeAsyncIterator()

        #expect(try await events.next() == .ready)
        await #expect(throws: RemoteError.timedOut) { _ = try await events.next() }
        // Whoever owns the connection finds out by being unable to use it, and starts a new one.
        await #expect(throws: RemoteError.disconnected) {
            try await socket.send(destination: String(repeating: "b", count: 64), ciphertext: Data([1]))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cloudflareSocketStaysOpenWhileTheRelayKeepsTalking() async throws {
        let endpoint = String(repeating: "b", count: 64)
        let (listener, url) = try await startSocketServer { connection in
            try await sendUpgrade(on: connection, frame: socketTextFrame(#"{"ready":true}"#))
            // Longer than the limit in total, never quiet for near as long as the limit itself.
            for _ in 0..<15 {
                try await Task.sleep(for: .milliseconds(400))
                try await sendToSocket(socketTextFrame(#"{"unavailable":"\#(endpoint)"}"#), on: connection)
            }
            await untilClientWrites(on: connection)
        }
        defer { listener.cancel() }
        let socket = try makeSocket(silenceLimit: .seconds(4))
        var events = await socket.listen(on: webSocketTask(url), attempt: UUID()).makeAsyncIterator()

        #expect(try await events.next() == .ready)
        for _ in 0..<15 { #expect(try await events.next() == .unavailable(endpointID: endpoint)) }
        await socket.disconnect()
    }

    /// One lane pouring output at a server must not hold back the others' health records, which the
    /// server gives five seconds. The relay here takes 50 ms to accept each frame.
    @Test(.timeLimit(.minutes(1)))
    func smallFramesGoAheadOfAFloodForTheSameServer() async throws {
        let endpoint = String(repeating: "b", count: 64)
        let (arrivals, arrived) = AsyncStream<Int>.makeStream()
        let (listener, url) = try await startSocketServer { connection in
            try await sendUpgrade(on: connection, frame: socketTextFrame(#"{"ready":true}"#))
            while let size = try await clientFrameSize(on: connection) {
                arrived.yield(size)
                try await Task.sleep(for: .milliseconds(50))
                try await sendToSocket(socketTextFrame(#"{"queued":"\#(endpoint)"}"#), on: connection)
            }
        }
        defer { listener.cancel() }
        let socket = try makeSocket(silenceLimit: .seconds(30))
        var events = await socket.listen(on: webSocketTask(url), attempt: UUID()).makeAsyncIterator()
        #expect(try await events.next() == .ready)

        let bulk = Data(repeating: 1, count: 16_000)
        let flood = (0..<40).map { _ in Task { try await socket.send(destination: endpoint, ciphertext: bulk) } }
        var seen = arrivals.makeAsyncIterator()
        _ = await seen.next()
        let started = ContinuousClock.now
        // Three other lanes, one health record each.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<3 { group.addTask { try await socket.send(destination: endpoint, ciphertext: Data([2])) } }
            try await group.waitForAll()
        }
        // Behind the flood they would have waited two seconds.
        #expect(started.duration(to: .now) < .milliseconds(1_500))
        for frame in flood { try await frame.value }
        await socket.disconnect()
    }

    /// The relay defers a frame it has no room for and takes a smaller one. A health record must not
    /// wait out the large frame's retries.
    @Test(.timeLimit(.minutes(1)))
    func aDeferredFrameDoesNotHoldUpSmallFramesForTheSameServer() async throws {
        let endpoint = String(repeating: "c", count: 64)
        let (arrivals, arrived) = AsyncStream<Int>.makeStream()
        let room = ContinuousClock.now.advanced(by: .seconds(2))
        let (listener, url) = try await startSocketServer { connection in
            try await sendUpgrade(on: connection, frame: socketTextFrame(#"{"ready":true}"#))
            while let size = try await clientFrameSize(on: connection) {
                arrived.yield(size)
                let taken = size < 1_000 || ContinuousClock.now > room
                try await sendToSocket(socketTextFrame(#"{"\#(taken ? "queued" : "deferred")":"\#(endpoint)"}"#), on: connection)
            }
        }
        defer { listener.cancel() }
        let socket = try makeSocket(silenceLimit: .seconds(30))
        var events = await socket.listen(on: webSocketTask(url), attempt: UUID()).makeAsyncIterator()
        #expect(try await events.next() == .ready)

        // Random, so that the connection's compression leaves it large.
        let bulk = (0..<2).map { _ in
            let large = Data((0..<16_000).map { _ in UInt8.random(in: .min ... .max) })
            return Task { try await socket.send(destination: endpoint, ciphertext: large) }
        }
        var seen = arrivals.makeAsyncIterator()
        _ = await seen.next()
        let started = ContinuousClock.now
        for _ in 0..<3 { try await socket.send(destination: endpoint, ciphertext: Data([2])) }
        #expect(started.duration(to: .now) < .milliseconds(1_500))
        for frame in bulk { try await frame.value }
        await socket.disconnect()
    }
}
