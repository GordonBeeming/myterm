import Darwin
import MyTermCore
import XCTest
@testable import MyTermPlatform

private final class OSAllocatedDescriptor: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptor: Int32?

    func set(_ value: Int32) {
        lock.withLock { descriptor = value }
    }

    func close() {
        lock.withLock {
            if let descriptor { Darwin.close(descriptor) }
            descriptor = nil
        }
    }
}

/// A listening Unix socket whose every wait has a deadline.
private struct SocketHost {
    let directory: URL
    let path: String
    private let descriptor: Int32

    init() throws {
        // A socket path has to fit in sockaddr_un, so the temporary directory is too deep.
        directory = URL(fileURLWithPath: "/private/tmp/mtc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        path = directory.appendingPathComponent("host.sock").path
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
    }

    func listen() throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        XCTAssertEqual(chmod(path, 0o600), 0)
        XCTAssertEqual(Darwin.listen(descriptor, 1), 0)
    }

    func accept() throws -> Int32 {
        try waitForInput(on: descriptor)
        let peer = Darwin.accept(descriptor, nil, nil)
        XCTAssertGreaterThanOrEqual(peer, 0)
        return peer
    }

    /// A stream may hand a header over in pieces.
    func read(_ count: Int, from peer: Int32) throws -> [UInt8] {
        var received: [UInt8] = []
        while received.count < count {
            try waitForInput(on: peer)
            var buffer = [UInt8](repeating: 0, count: count - received.count)
            let length = Darwin.read(peer, &buffer, buffer.count)
            guard length > 0 else { break }
            received += buffer[0..<length]
        }
        return received
    }

    func waitForInput(on file: Int32) throws {
        var entry = pollfd(fd: file, events: Int16(POLLIN), revents: 0)
        guard poll(&entry, 1, 5_000) == 1 else { throw CocoaError(.fileReadUnknown) }
    }

    func close() {
        Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: directory)
    }
}

final class ConversationSocketTransportOfflineTests: XCTestCase {
    private let probe = ConversationFrame(kind: 0xA1, payload: Data("{}".utf8))

    func testReportsNotConnectedThenConnectsWhenTheHostAppears() async throws {
        let host = try SocketHost()
        defer { host.close() }
        let transport = ConversationSocketTransport(
            path: host.path, initialDelay: 0.02, maximumDelay: 0.05, authenticate: { _ in })
        defer { transport.close() }
        do {
            try await transport.send(probe)
            XCTFail("Nothing is listening yet")
        } catch {}

        let connected = expectation(description: "connected")
        let disconnected = expectation(description: "disconnected")
        connected.assertForOverFulfill = false
        disconnected.assertForOverFulfill = false
        let watcher = watch(transport, connected: connected, disconnected: disconnected)
        defer { watcher.cancel() }
        try host.listen()
        let peer = try host.accept()
        await fulfillment(of: [connected], timeout: 5)

        try await transport.send(probe)
        XCTAssertEqual(try host.read(5, from: peer).count, 5)

        Darwin.close(peer)
        await fulfillment(of: [disconnected], timeout: 5)
    }

    /// The reader must not give the descriptor up while `close` is still about to shut it down,
    /// or the number could already belong to another file.
    func testClosingNeverShutsDownADescriptorTheReaderHasGivenUp() async throws {
        let host = try SocketHost()
        defer { host.close() }
        try host.listen()
        let peer = OSAllocatedDescriptor()
        let stillOpen = expectation(description: "the descriptor was still open")
        // Releasing the transport closes it again, and may find the reader still on its way out.
        stillOpen.assertForOverFulfill = false
        let transport = ConversationSocketTransport(
            path: host.path, initialDelay: 0.02, maximumDelay: 0.05, authenticate: { _ in },
            beforeShutdown: { descriptor in
                // Ending the stream sends the reader to close the descriptor right now.
                peer.close()
                usleep(200_000)
                if fcntl(descriptor, F_GETFD) != -1 { stillOpen.fulfill() }
            })
        let connected = expectation(description: "connected")
        connected.assertForOverFulfill = false
        let watcher = watch(transport, connected: connected, disconnected: nil)
        defer { watcher.cancel() }
        peer.set(try host.accept())
        await fulfillment(of: [connected], timeout: 5)

        transport.close()

        await fulfillment(of: [stillOpen], timeout: 1)
    }

    func testAWriteCancelledWhileQueuedIsNeverSent() async throws {
        let host = try SocketHost()
        defer { host.close() }
        try host.listen()
        let transport = ConversationSocketTransport(
            path: host.path, initialDelay: 0.02, maximumDelay: 0.05, authenticate: { _ in })
        defer { transport.close() }
        let connected = expectation(description: "connected")
        connected.assertForOverFulfill = false
        let watcher = watch(transport, connected: connected, disconnected: nil)
        defer { watcher.cancel() }
        let peer = try host.accept()
        defer { Darwin.close(peer) }
        await fulfillment(of: [connected], timeout: 5)

        // Larger than the socket buffer, so this write holds the queue until the peer reads.
        let large = ConversationFrame(kind: 0xA1, payload: Data(repeating: 1, count: 65_536))
        let first = Task { [probe = large] in try await transport.send(probe) }
        try host.waitForInput(on: peer)
        let second = Task { try await transport.send(ConversationFrame(kind: 0xA2, payload: Data("{}".utf8))) }
        try await Task.sleep(for: .milliseconds(100))
        second.cancel()

        XCTAssertEqual(try host.read(5 + large.payload.count, from: peer).count, 5 + large.payload.count)
        try await first.value
        do {
            try await second.value
            XCTFail("The cancelled write should not report success")
        } catch is CancellationError {}
        try await transport.send(ConversationFrame(kind: 0xA3, payload: Data()))
        XCTAssertEqual(try host.read(5, from: peer).first, 0xA3)
    }

    func testAConsumerThatFallsBehindHoldsTheHostBackInsteadOfBufferingEverything() async throws {
        let host = try SocketHost()
        defer { host.close() }
        try host.listen()
        let limit = 64 * 1024
        let transport = ConversationSocketTransport(
            path: host.path, initialDelay: 0.02, maximumDelay: 0.05, authenticate: { _ in },
            beforeShutdown: nil, bufferLimit: limit)
        defer { transport.close() }
        let peer = try host.accept()
        defer { Darwin.close(peer) }

        let frameCount = 64
        let payload = 32 * 1024
        let frame = try ConversationFrameCodec.encode(
            ConversationFrame(kind: 0xA2, payload: Data(repeating: 1, count: payload)))
        let allWritten = expectation(description: "the host got every frame out")
        allWritten.isInverted = true
        let drained = expectation(description: "every frame written")
        Thread {
            for _ in 0..<frameCount {
                frame.withUnsafeBytes { buffer in
                    var offset = 0
                    while offset < buffer.count {
                        let written = Darwin.write(peer, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                        guard written > 0 else { return }
                        offset += written
                    }
                }
            }
            allWritten.fulfill()
            drained.fulfill()
        }.start()

        await fulfillment(of: [allWritten], timeout: 0.5)
        XCTAssertLessThanOrEqual(transport.queue.bufferedBytes, limit + payload + 1024)

        var received = 0
        var events = transport.events.makeAsyncIterator()
        while received < frameCount, let event = await events.next() {
            if case .frame = event { received += 1 }
        }
        XCTAssertEqual(received, frameCount)
        await fulfillment(of: [drained], timeout: 5)
    }

    private func watch(_ transport: ConversationSocketTransport, connected: XCTestExpectation,
                       disconnected: XCTestExpectation?) -> Task<Void, Never> {
        let events = transport.events
        return Task {
            for await event in events {
                switch event {
                case .connected: connected.fulfill()
                case .disconnected: disconnected?.fulfill()
                case .frame: break
                }
            }
        }
    }
}
