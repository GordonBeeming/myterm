import Foundation
import os

@MainActor
final class CompanionConnectionWorkQueue {
    struct Limits: Sendable {
        let maximumItems: Int
        let maximumBytes: Int

        static let incoming = Limits(maximumItems: 64, maximumBytes: 8 * 1_024 * 1_024)
        static let outbound = Limits(maximumItems: 4_096, maximumBytes: 32 * 1_024 * 1_024)
        /// Frames for one conversation host, held apart so a stalled one holds nothing else up.
        static let conversation = Limits(maximumItems: 64, maximumBytes: 4 * 1_024 * 1_024)
    }

    struct Overflow: LocalizedError {
        enum Reason: String {
            case invalidCost = "invalid message size"
            case messageSize = "individual message byte limit"
            case itemCount = "pending message count limit"
            case totalBytes = "pending byte limit"
        }

        let reason: Reason
        let queuedItems: Int
        let queuedBytes: Int
        let incomingBytes: Int
        let limits: Limits

        var errorDescription: String? {
            "\(reason.rawValue): queued messages \(queuedItems)/\(limits.maximumItems), "
                + "queued bytes \(queuedBytes)/\(limits.maximumBytes), incoming bytes \(incomingBytes)"
        }
    }

    private let limits: Limits

    private struct Item {
        let cost: Int
        let operation: @MainActor () async -> Void
        /// Yields once the operation has run; finishes without yielding if it was dropped.
        var completion: AsyncStream<Void>.Continuation?
    }

    private var items: [Item?] = []
    private var head = 0
    private var queuedItems: Int { items.count - head }
    var hasPendingOperations: Bool { queuedItems > 0 }
    private var queuedBytes = 0
    private var worker: Task<Void, Never>?
    private var cancellations = 0
    /// Callers waiting for the queue to have room again.
    private var roomWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    nonisolated init(limits: Limits = .incoming) {
        self.limits = limits
    }

    func enqueue(cost: Int, operation: @escaping @MainActor () async -> Void) throws {
        try append(Item(cost: cost, operation: operation))
    }

    /// Waits until the queue is under a quarter of both limits, adds the operation and returns once
    /// it has run. A caller that sends one thing at a time this way can never overflow the queue and
    /// leaves the rest of it to everyone else. Throws if the queue or the caller is cancelled; an
    /// operation whose caller was cancelled before its turn does not run.
    func enqueueWaiting(cost: Int, operation: @escaping @MainActor () async -> Void) async throws {
        let cancellationsBefore = cancellations
        while queuedItems >= limits.maximumItems / 4 || queuedBytes >= limits.maximumBytes / 4 {
            let id = UUID()
            let (room, continuation) = AsyncStream<Void>.makeStream()
            roomWaiters[id] = continuation
            for await _ in room { break }
            roomWaiters[id] = nil
            try Task.checkCancellation()
            guard cancellations == cancellationsBefore else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard cancellations == cancellationsBefore else { throw CancellationError() }
        let (done, continuation) = AsyncStream<Void>.makeStream()
        // Set by the cancel itself, not once this task runs again: the queue may get there first.
        let isWanted = OSAllocatedUnfairLock(initialState: true)
        try append(Item(cost: cost, operation: {
            guard isWanted.withLock({ $0 }) else { return }
            await operation()
        }, completion: continuation))
        try await withTaskCancellationHandler {
            for await _ in done { return }
            throw CancellationError()
        } onCancel: {
            isWanted.withLock { $0 = false }
        }
    }

    private func append(_ item: Item) throws {
        let cost = item.cost
        let reason: Overflow.Reason?
        if cost < 0 { reason = .invalidCost }
        else if cost > limits.maximumBytes { reason = .messageSize }
        else if queuedItems >= limits.maximumItems { reason = .itemCount }
        else if queuedBytes > limits.maximumBytes - cost { reason = .totalBytes }
        else { reason = nil }
        if let reason {
            throw Overflow(reason: reason, queuedItems: queuedItems, queuedBytes: queuedBytes,
                           incomingBytes: cost, limits: limits)
        }
        items.append(item)
        queuedBytes += cost
        if worker == nil {
            worker = Task { [weak self] in await self?.drain() }
        }
    }

    func cancel() {
        worker?.cancel()
        worker = nil
        for item in items[head...] { item?.completion?.finish() }
        items.removeAll()
        head = 0
        queuedBytes = 0
        cancellations += 1
        signalRoom()
    }

    func cancelAndWaitForCurrentOperation() async {
        let activeWorker = worker
        cancel()
        await activeWorker?.value
    }

    private func signalRoom() {
        for waiter in roomWaiters.values { waiter.yield() }
    }

    private func drain() async {
        while !Task.isCancelled, queuedItems > 0 {
            guard let item = items[head] else {
                preconditionFailure("Pending queue entry is missing")
            }
            items[head] = nil
            head += 1
            queuedBytes -= item.cost
            if head == items.count {
                items.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 1_024, head >= items.count / 2 {
                items.removeFirst(head)
                head = 0
            }
            await item.operation()
            item.completion?.yield()
            item.completion?.finish()
            signalRoom()
        }
        // A cancelled worker has already been replaced or cleared; it must not forget a newer one.
        guard !Task.isCancelled else { return }
        worker = nil
        if queuedItems > 0 {
            worker = Task { [weak self] in await self?.drain() }
        }
    }
}
