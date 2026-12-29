import Foundation
import os

/// Asks a server whether it speaks the conversation protocol, on a connection of its own: an older
/// server closes the stream on a frame kind it does not know, which must never happen to a terminal.
public actor RelayConversationSupport {
    private enum Answer {
        case supported
        /// A server that offers conversations says this while its conversation host restarts.
        case notNow
        /// The stream ended without an answer. A server without conversations does that, and so
        /// does a connection that drops.
        case closed
        case silent
        case unsupported
    }

    private let retryAfter: Duration
    private let retryDelays: [Duration]
    private let timeout: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var failures: [String: ContinuousClock.Instant] = [:]

    public init(retryAfter: Duration = .seconds(600),
                retryDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16)],
                timeout: Duration = .seconds(10),
                now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock().now }) {
        self.retryAfter = retryAfter
        self.retryDelays = retryDelays
        self.timeout = timeout
        self.now = now
    }

    /// Throws when the server could not be reached, did not answer in time or the check was
    /// cancelled, none of which says anything about its support. No connection is held between attempts.
    public func supportsConversations(server: String, hello: RelayConversationFrame,
                                      open: RelayServerOpener) async throws -> Bool {
        if let failed = failures[server] {
            if now() - failed < retryAfter { return false }
            failures[server] = nil
        }
        let request = try NativeTerminalWire.frame(hello.kind, payload: hello.payload)
        var delays = retryDelays[...]
        // A closed stream is asked about again fewer times: an old server answers that way.
        var closedRetries = retryDelays.prefix(2)[...]
        while true {
            switch try await ask(request, open: open) {
            case .supported:
                return true
            case .notNow:
                if let delay = delays.popFirst() {
                    try await Task.sleep(for: delay)
                    continue
                }
            case .closed:
                if let delay = closedRetries.popFirst() {
                    try await Task.sleep(for: delay)
                    continue
                }
            case .silent:
                throw RemoteError.timedOut
            case .unsupported:
                break
            }
            failures[server] = now()
            return false
        }
    }

    private func ask(_ request: Data, open: RelayServerOpener) async throws -> Answer {
        let answer = OSAllocatedUnfairLock<Answer?>(initialState: nil)
        let timeout = self.timeout
        do {
            try await open { stream in
                try await stream.send(request)
                let received = await Self.awaitReply(on: stream, timeout: timeout)
                try Task.checkCancellation()
                answer.withLock { $0 = received }
            }
        } catch {
            try Task.checkCancellation()
            // An answer already in hand outlives a failure to close the connection cleanly.
            if answer.withLock({ $0 }) == nil { throw error }
        }
        guard let received = answer.withLock({ $0 }) else { throw RemoteError.disconnected }
        return received
    }

    private static func awaitReply(on stream: any RelayServerByteStream, timeout: Duration) async -> Answer {
        await withTaskGroup(of: Answer.self) { group in
            group.addTask {
                var splitter = RelayFrameSplitter()
                do {
                    for try await record in stream.incoming {
                        for frame in try splitter.append(record) {
                            guard let kind = frame.first, RelayConversationFrame.replyKinds.contains(kind) else {
                                continue
                            }
                            if kind == RelayConversationFrame.helloReplyKind { return .supported }
                            return Self.refusal(Data(frame.dropFirst(5)))
                        }
                    }
                } catch {
                    // A stream the server cut on the unknown frame is its way of saying no.
                    return .closed
                }
                return .closed
            }
            group.addTask {
                do { try await Task.sleep(for: timeout) } catch {
                    // Cancellation ends the wait early; the caller checks for it before using this.
                    return .silent
                }
                return .silent
            }
            let first = await group.next() ?? .silent
            group.cancelAll()
            return first
        }
    }

    private static func refusal(_ payload: Data) -> Answer {
        struct Refusal: Decodable { let code: String }
        do {
            // A restarting host refuses, fails or is busy; none of those is about its version.
            let temporary = ["unsupported", "internal", "busy"]
            return temporary.contains(try JSONDecoder().decode(Refusal.self, from: payload).code)
                ? .notNow : .unsupported
        } catch {
            return .unsupported
        }
    }
}
