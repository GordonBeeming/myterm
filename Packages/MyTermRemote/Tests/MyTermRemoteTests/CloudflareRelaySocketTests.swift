import CryptoKit
import Foundation
import Network
import Testing

@testable import MyTermRemote

@Test(.timeLimit(.minutes(1)))
func cloudflareSocketReceivesMaximumRelayFrameWithCompressionOverhead() async throws {
    let ciphertext = Data(repeating: 0xab, count: CloudflareCompanionTransport.maximumPayloadBytes)
    let frame = Data(repeating: 0x12, count: 32) + Data(repeating: 0x34, count: 16) + ciphertext
    let responseFrame = compressedWebSocketFrame(frame)
    let (listener, url) = try await startServer { connection in
        try await sendUpgrade(on: connection, frame: responseFrame)
        // Let the client read the frame before closing the TCP connection.
        await untilClientWrites(on: connection)
    }
    defer { listener.cancel() }
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let socket = CloudflareRelaySocket.makeWebSocketTask(
        session: session, request: URLRequest(url: url, timeoutInterval: 5)
    )
    defer { socket.cancel(with: .normalClosure, reason: nil) }
    socket.resume()

    guard case .data(let received) = try await socket.receive() else {
        Issue.record("Expected a binary relay frame")
        return
    }
    #expect(received == frame)
    #expect(try CloudflareRelayFrame.received(received).ciphertext == ciphertext)
    #expect(throws: RemoteError.messageTooLarge) {
        try CloudflareRelayFrame.received(received + Data([0]))
    }
}

/// The state a Mac was left in overnight: TCP said the socket was open and the relay had gone.
@Test(.timeLimit(.minutes(1)))
func cloudflareSocketEndsWhenTheRelayGoesSilent() async throws {
    let (listener, url) = try await startServer { connection in
        try await sendUpgrade(on: connection, frame: textFrame(#"{"ready":true}"#))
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
    let (listener, url) = try await startServer { connection in
        try await sendUpgrade(on: connection, frame: textFrame(#"{"ready":true}"#))
        // Longer than the limit in total, never quiet for near as long as the limit itself.
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(400))
            try await send(textFrame(#"{"unavailable":"\#(endpoint)"}"#), on: connection)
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
    let (listener, url) = try await startServer { connection in
        try await sendUpgrade(on: connection, frame: textFrame(#"{"ready":true}"#))
        while let size = try await clientFrameSize(on: connection) {
            arrived.yield(size)
            try await Task.sleep(for: .milliseconds(50))
            try await send(textFrame(#"{"queued":"\#(endpoint)"}"#), on: connection)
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
    let (listener, url) = try await startServer { connection in
        try await sendUpgrade(on: connection, frame: textFrame(#"{"ready":true}"#))
        while let size = try await clientFrameSize(on: connection) {
            arrived.yield(size)
            let taken = size < 1_000 || ContinuousClock.now > room
            try await send(textFrame(#"{"\#(taken ? "queued" : "deferred")":"\#(endpoint)"}"#), on: connection)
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

private func startServer(
    _ serve: @escaping @Sendable (NWConnection) async throws -> Void
) async throws -> (NWListener, URL) {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        Task {
            defer { connection.cancel() }
            do { try await serve(connection) } catch { Issue.record(error) }
        }
    }
    let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
        listener.stateUpdateHandler = { [listener] state in
            switch state {
            case .ready:
                listener.stateUpdateHandler = nil
                if let port = listener.port { continuation.resume(returning: port.rawValue) }
                else { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
            case .failed(let error):
                listener.stateUpdateHandler = nil
                continuation.resume(throwing: error)
            default: break
            }
        }
        listener.start(queue: .global())
    }
    return (listener, try #require(URL(string: "ws://127.0.0.1:\(port)/")))
}

private func untilClientWrites(on connection: NWConnection) async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { _, _, _, _ in
            continuation.resume()
        }
    }
}

private func textFrame(_ text: String) -> Data {
    let payload = Data(text.utf8)
    precondition(payload.count < 126)
    return Data([0x81, UInt8(payload.count)]) + payload
}

private func send(_ data: Data, on connection: NWConnection) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.send(content: data, completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        })
    }
}

private func compressedWebSocketFrame(_ payload: Data) -> Data {
    // Stored DEFLATE blocks deterministically reproduce expansion without depending on a compressor.
    var compressed = Data()
    let blockSize = Int(UInt16.max)
    for offset in stride(from: 0, to: payload.count, by: blockSize) {
        let count = min(blockSize, payload.count - offset)
        compressed.append(0)
        var length = UInt16(count).littleEndian
        var inverseLength = (~UInt16(count)).littleEndian
        withUnsafeBytes(of: &length) { compressed.append(contentsOf: $0) }
        withUnsafeBytes(of: &inverseLength) { compressed.append(contentsOf: $0) }
        compressed.append(payload.dropFirst(offset).prefix(count))
    }
    // permessage-deflate omits the four-byte sync-flush trailer.
    compressed.append(0)
    var frame = Data([0xc2, 127])
    var length = UInt64(compressed.count).bigEndian
    withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
    frame.append(compressed)
    return frame
}

private func sendUpgrade(on connection: NWConnection, frame: Data) async throws {
    var request = Data()
    while request.range(of: Data("\r\n\r\n".utf8)) == nil {
        let chunk: Data = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: URLError(.networkConnectionLost)) }
            }
        }
        request.append(chunk)
        guard request.count <= 4096 else { throw URLError(.badServerResponse) }
    }
    let headers = String(decoding: request, as: UTF8.self).components(separatedBy: "\r\n")
    let key = try #require(headers.first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
        .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces))
    let challenge = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    let accept = Data(Insecure.SHA1.hash(data: Data(challenge.utf8))).base64EncodedString()
    let response = [
        "HTTP/1.1 101 Switching Protocols",
        "Upgrade: websocket",
        "Connection: Upgrade",
        "Sec-WebSocket-Accept: \(accept)",
        "Sec-WebSocket-Extensions: permessage-deflate", "", "",
    ].joined(separator: "\r\n")
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        connection.send(content: Data(response.utf8) + frame, isComplete: true,
                        completion: .contentProcessed { error in
            if let error { continuation.resume(throwing: error) }
            else { continuation.resume() }
        })
    }
}
