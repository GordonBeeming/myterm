import Foundation
import Network
import Testing
@testable import MyTermRemote

private func slowlyCounted(_ connection: NWConnection) async throws -> Int {
    var total = 0
    while true {
        let received: (count: Int, complete: Bool) = try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { data, _, complete, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (data?.count ?? 0, complete)) }
            }
        }
        total += received.count
        if received.complete { return total }
        try await Task.sleep(for: .milliseconds(2))
    }
}

struct BrowserTunnelOfflineTests {
    @Test(.timeLimit(.minutes(1))) func refusedBrowserDestinationClosesPromptlyWithoutDisconnecting()
        async throws
    {
        // Release a freshly allocated loopback port immediately before attempting a refused connection.
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(descriptor >= 0)
        guard descriptor >= 0 else { return }
        var ownsDescriptor = true
        defer { if ownsDescriptor { Darwin.close(descriptor) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)
        guard bound == 0 else { return }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let located = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(descriptor, $0, &length)
            }
        }
        #expect(located == 0)
        guard located == 0 else { return }
        Darwin.close(descriptor)
        ownsDescriptor = false
        let recorder = BrowserFrameRecorder()
        let host = RemoteBrowserHostTunnel(send: { await recorder.append($0) })
        let started = ContinuousClock.now
        try await host.receive(
            .init(
                streamID: UUID(), action: .open, host: "127.0.0.1",
                port: UInt16(bigEndian: address.sin_port)))
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(await recorder.closes() == 1)
        #expect(await host.hasOpenStreams() == false)
        // A normal later message remains processable on the same paired connection.
        try await host.receive(.init(streamID: UUID(), action: .ack))
        await host.closeAll()
    }

    /// The far end closing must not throw away what the web view has yet to read.
    @Test(.timeLimit(.minutes(1))) func closingABrowserStreamDeliversEverythingWrittenToASlowReader()
        async throws
    {
        let (sent, frames) = AsyncStream.makeStream(of: BrowserTunnelParameters.self)
        let proxy = RemoteBrowserProxy { frames.yield($0) }
        let endpoint = try await proxy.start()
        let port = try #require(NWEndpoint.Port(rawValue: endpoint.port))
        let reader = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        reader.start(queue: .global())
        defer { reader.cancel() }
        let authorization = Data("\(endpoint.username):\(endpoint.password)".utf8).base64EncodedString()
        reader.send(content: Data("CONNECT localhost:80 HTTP/1.1\r\nProxy-Authorization: Basic \(authorization)\r\n\r\n".utf8),
                    completion: .idempotent)
        let count = Task { try await slowlyCounted(reader) }
        var frame = sent.makeAsyncIterator()
        let id = try #require(await frame.next()).streamID
        try await proxy.receive(.init(streamID: id, action: .opened))
        let pieces = 32
        for _ in 0..<pieces {
            try await proxy.receive(.init(streamID: id, action: .data, bytes: Data(repeating: 7, count: 32_768)))
            #expect(try #require(await frame.next()).action == .ack)
        }
        try await proxy.receive(.init(streamID: id, action: .close))
        let established = "HTTP/1.1 200 Connection Established\r\n\r\n".utf8.count
        #expect(try await count.value == established + pieces * 32_768)
        await proxy.stop()
    }
}
