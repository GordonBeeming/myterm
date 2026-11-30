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
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    listener.newConnectionHandler = { connection in
        connection.start(queue: .global())
        Task {
            defer { connection.cancel() }
            do {
                try await sendUpgrade(on: connection, frame: responseFrame)
                // Let the client read the frame before closing the TCP connection.
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 256) { _, _, _, _ in
                        continuation.resume()
                    }
                }
            } catch {
                Issue.record(error)
            }
        }
    }
    defer { listener.cancel() }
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
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)/"))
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
