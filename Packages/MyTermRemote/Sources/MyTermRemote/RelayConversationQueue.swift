import Foundation
import os

/// Conversation events waiting for their one reader, bounded so that a reader which has stalled
/// cannot hold everything a server pushes. Past the bound the queued events are dropped and the
/// reader is told to start the conversation channel again, which replays what it missed. The
/// terminal on the same connection is not touched.
public final class RelayConversationQueue: Sendable {
    private struct State {
        /// A slice, so taking from the front does not move the rest.
        var events = ArraySlice<RelayConversationEvent>()
        var bytes = 0
        var waiter: CheckedContinuation<RelayConversationEvent?, Never>?
        var finished = false
    }

    private let limit: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(limit: Int) { self.limit = limit }

    func push(_ event: RelayConversationEvent) {
        let limit = self.limit
        let waiter = state.withLock { state -> CheckedContinuation<RelayConversationEvent?, Never>? in
            guard !state.finished else { return nil }
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.events.append(event)
            if case .frame(let frame) = event { state.bytes += frame.payload.count }
            if state.bytes > limit {
                state.events = [.disconnected, .connected]
                state.bytes = 0
            }
            return nil
        }
        waiter?.resume(returning: event)
    }

    func finish() {
        let waiter = state.withLock { state in
            state.finished = true
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume(returning: nil)
    }

    /// nil once the link has closed, or when the reader is cancelled.
    public func next() async -> RelayConversationEvent? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ready = state.withLock { state -> RelayConversationEvent?? in
                    if let event = state.events.popFirst() {
                        if case .frame(let frame) = event { state.bytes -= frame.payload.count }
                        return .some(event)
                    }
                    guard !state.finished, !Task.isCancelled, state.waiter == nil else { return .some(nil) }
                    state.waiter = continuation
                    return nil
                }
                if let ready { continuation.resume(returning: ready) }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                defer { state.waiter = nil }
                return state.waiter
            }
            waiter?.resume(returning: nil)
        }
    }
}
