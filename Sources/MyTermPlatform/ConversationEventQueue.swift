import Foundation
import MyTermCore

/// What the socket reader has decoded and the session has not taken yet. When it is full the
/// reader waits, so it stops draining the socket and the host's own bounded queue applies.
final class ConversationEventQueue: @unchecked Sendable {
    /// Charged for every entry on top of its payload, so tiny frames are bounded too.
    private static let entryCost = 64

    private let limit: Int
    private let condition = NSCondition()
    private var entries: [(event: ConversationTransportEvent, cost: Int)] = []
    private var bytes = 0
    private var waiter: CheckedContinuation<ConversationTransportEvent?, Never>?
    private var isFinished = false

    init(limit: Int) {
        self.limit = limit
    }

    var bufferedBytes: Int {
        condition.withLock { bytes }
    }

    /// Blocks the calling thread while the queue is full.
    func push(_ event: ConversationTransportEvent) {
        let cost: Int = if case .frame(let frame) = event { frame.payload.count + Self.entryCost } else { Self.entryCost }
        condition.lock()
        while bytes >= limit, !isFinished { condition.wait() }
        guard !isFinished else { return condition.unlock() }
        if let waiter {
            self.waiter = nil
            condition.unlock()
            waiter.resume(returning: event)
            return
        }
        entries.append((event, cost))
        bytes += cost
        condition.unlock()
    }

    /// For the one consumer.
    func next() async -> ConversationTransportEvent? {
        await withCheckedContinuation { continuation in
            condition.lock()
            if !entries.isEmpty {
                let entry = entries.removeFirst()
                bytes -= entry.cost
                condition.signal()
                condition.unlock()
                continuation.resume(returning: entry.event)
            } else if isFinished {
                condition.unlock()
                continuation.resume(returning: nil)
            } else {
                waiter = continuation
                condition.unlock()
            }
        }
    }

    /// Releases both sides. What was already queued can still be taken.
    func finish() {
        condition.lock()
        isFinished = true
        let waiter = self.waiter
        self.waiter = nil
        condition.broadcast()
        condition.unlock()
        waiter?.resume(returning: nil)
    }
}
