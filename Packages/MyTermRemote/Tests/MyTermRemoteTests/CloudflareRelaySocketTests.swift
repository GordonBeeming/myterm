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
    let socket = try makeSocket(silenceLimit: .milliseconds(500))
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
        // Three times the limit in total, never quiet for as long as the limit itself.
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(200))
            try await send(textFrame(#"{"unavailable":"\#(endpoint)"}"#), on: connection)
        }
        await untilClientWrites(on: connection)
    }
    defer { listener.cancel() }
    let socket = try makeSocket(silenceLimit: .seconds(1))
    var events = await socket.listen(on: webSocketTask(url), attempt: UUID()).makeAsyncIterator()

    #expect(try await events.next() == .ready)
    for _ in 0..<15 { #expect(try await events.next() == .unavailable(endpointID: endpoint)) }
    await socket.disconnect()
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
