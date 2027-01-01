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
    let (listener, url) = try await startSocketServer { connection in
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
