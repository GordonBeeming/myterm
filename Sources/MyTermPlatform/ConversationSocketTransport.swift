import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import os

/// Carries conversation frames over the conversation host's Unix socket, reconnecting with backoff
/// for as long as it lives. It never replays a frame: what was not written is reported to the caller.
public final class ConversationSocketTransport: ConversationTransport, @unchecked Sendable {
    public let isRelayed = false
    public typealias Authenticate = @Sendable (Int32) throws -> Void

    public let events: AsyncStream<ConversationTransportEvent>
    let queue: ConversationEventQueue
    private let path: String
    private let authenticate: Authenticate
    private let initialDelay: TimeInterval
    private let maximumDelay: TimeInterval
    /// Every write and every close happens here, so a descriptor is never closed under a write.
    private let writes = DispatchQueue(label: "myterm.conversation.write", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let wake = DispatchSemaphore(value: 0)
    /// For tests: runs at the point `close` is about to shut the connection down.
    private let beforeShutdown: (@Sendable (Int32) -> Void)?

    private struct State {
        var descriptor: Int32?
        /// Which connection the descriptor belongs to, so nothing queued for one is written to the next.
        var connection = 0
        var isClosed = false
    }

    public convenience init(path: String, initialDelay: TimeInterval = 0.25, maximumDelay: TimeInterval = 5,
                            authenticate: @escaping Authenticate) {
        self.init(path: path, initialDelay: initialDelay, maximumDelay: maximumDelay,
                  authenticate: authenticate, beforeShutdown: nil)
    }

    init(path: String, initialDelay: TimeInterval, maximumDelay: TimeInterval,
         authenticate: @escaping Authenticate, beforeShutdown: (@Sendable (Int32) -> Void)?,
         bufferLimit: Int = 8 * 1024 * 1024) {
        self.beforeShutdown = beforeShutdown
        self.path = path
        self.initialDelay = initialDelay
        self.maximumDelay = maximumDelay
        self.authenticate = authenticate
        let queue = ConversationEventQueue(limit: bufferLimit)
        self.queue = queue
        events = AsyncStream(unfolding: { await queue.next() }, onCancel: { queue.finish() })
        // The thread captures what it needs and not the transport, so releasing the transport ends it.
        let thread = Thread { [path, initialDelay, maximumDelay, writes, state, wake, queue] in
            Self.run(path: path, authenticate: authenticate, initialDelay: initialDelay, maximumDelay: maximumDelay,
                     writes: writes, state: state, wake: wake, queue: queue)
        }
        thread.name = "myterm.conversation.read"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    deinit { close() }

    public func close() {
        // Shut down while holding the lock the reader needs to give the descriptor up, so its
        // number cannot have been closed and handed to something else.
        state.withLock { [beforeShutdown] state in
            state.isClosed = true
            guard let descriptor = state.descriptor else { return }
            beforeShutdown?(descriptor)
            shutdown(descriptor, SHUT_RDWR)
        }
        wake.signal()
        queue.finish()
    }

    public func send(_ frame: ConversationFrame) async throws {
        let data = try ConversationFrameCodec.encode(frame)
        let connection = state.withLock { $0.descriptor == nil ? nil : $0.connection }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
                writes.async { [state] in
                    // Nobody is waiting for a frame whose caller gave up, and sending it later would
                    // act on a request already reported as failed. Once writing starts it finishes,
                    // so a frame is never cut.
                    guard !cancelled.withLock({ $0 }) else {
                        result.resume(throwing: CancellationError())
                        return
                    }
                    guard let descriptor = state.withLock({ $0.connection == connection ? $0.descriptor : nil }) else {
                        result.resume(throwing: ConversationSessionError.notConnected)
                        return
                    }
                    do {
                        try Self.write(data, to: descriptor)
                        result.resume()
                    } catch {
                        // A partial frame leaves the stream with no boundary, so the connection goes.
                        shutdown(descriptor, SHUT_RDWR)
                        result.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func write(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base.advanced(by: offset), buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw ConversationSessionError.disconnected }
                offset += written
            }
        }
    }

    private static func run(
        path: String, authenticate: Authenticate, initialDelay: TimeInterval, maximumDelay: TimeInterval,
        writes: DispatchQueue, state: OSAllocatedUnfairLock<State>, wake: DispatchSemaphore,
        queue: ConversationEventQueue
    ) {
        let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "conversations")
        var delay = initialDelay
        while !state.withLock({ $0.isClosed }) {
            var descriptor: Int32?
            do {
                let connected = try SessionHostSocket.connect(path: path)
                descriptor = connected
                try authenticate(connected)
                try configure(connected)
            } catch {
                if let descriptor { Darwin.close(descriptor) }
                logger.debug("No conversation host yet: \(error.localizedDescription, privacy: .public)")
                _ = wake.wait(timeout: .now() + delay)
                delay = min(delay * 2, maximumDelay)
                continue
            }
            guard let descriptor else { continue }
            let accepted = state.withLock { state in
                guard !state.isClosed else { return false }
                state.descriptor = descriptor
                state.connection += 1
                return true
            }
            guard accepted else {
                Darwin.close(descriptor)
                break
            }
            queue.push(.connected)
            let started = Date()
            read(descriptor, into: queue, logger: logger)
            shutdown(descriptor, SHUT_RDWR)
            writes.sync {
                state.withLock { $0.descriptor = nil }
                _ = Darwin.close(descriptor)
            }
            queue.push(.disconnected)
            // A host that accepts and drops at once must not be retried in a tight loop.
            delay = Date().timeIntervalSince(started) > maximumDelay ? initialDelay : min(delay * 2, maximumDelay)
            if !state.withLock({ $0.isClosed }) { _ = wake.wait(timeout: .now() + delay) }
        }
    }

    private static func configure(_ descriptor: Int32) throws {
        var enabled: Int32 = 1
        var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
        var unlimited = timeval()
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout,
                         socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &unlimited,
                         socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw SessionHostError.system("configure conversation socket", errno)
        }
    }

    private static func read(_ descriptor: Int32,
                             into queue: ConversationEventQueue,
                             logger: Logger) {
        var decoder = ConversationFrameDecoder()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            do {
                for frame in try decoder.append(Data(buffer[0..<count])) { queue.push(.frame(frame)) }
            } catch {
                logger.error("Dropped the conversation connection: \(String(describing: error), privacy: .public)")
                return
            }
        }
    }
}
