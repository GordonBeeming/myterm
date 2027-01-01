import Foundation
import os

/// Shares a few of a server's lanes among many takers of one kind, so that they cannot use up the
/// lanes everything else needs. A taker over the limit waits its turn.
actor LaneBudget {
    private let limit: Int
    private var holders: Set<UUID> = []
    private var queue: [(id: UUID, turn: CheckedContinuation<Void, Error>)] = []

    init(limit: Int) {
        self.limit = limit
    }

    /// Waits for as long as it takes, or until cancelled. Balance with `release`.
    func acquire(_ id: UUID) async throws {
        try Task.checkCancellation()
        if holders.count < limit, queue.isEmpty {
            holders.insert(id)
            return
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { turn in
                queue.append((id, turn))
            }
        } onCancel: {
            Task { await self.release(id) }
        }
        if Task.isCancelled {
            release(id)
            throw CancellationError()
        }
    }

    /// Gives up a lane, or a place in the queue. Safe to call more than once.
    func release(_ id: UUID) {
        if let waiting = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: waiting).turn.resume(throwing: CancellationError())
        }
        guard holders.remove(id) != nil else { return }
        while holders.count < limit, !queue.isEmpty {
            let next = queue.removeFirst()
            holders.insert(next.id)
            next.turn.resume()
        }
    }
}

/// The budgets of one server's lanes, shared by every client of it over one connection.
struct AccountLaneBudgets: Sendable {
    static let uploadLimit = 2

    /// Every tunnel to the server takes the one lane this holds.
    let tunnels = AccountTunnelMux()
    let uploads = LaneBudget(limit: AccountLaneBudgets.uploadLimit)
}
