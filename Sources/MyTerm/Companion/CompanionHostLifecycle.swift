import Foundation
import MyTermCore
import MyTermRemote

struct CompanionReconnectPolicy: Equatable {
    let maximumExponent: Int
    let maximumDelay: TimeInterval

    init(maximumExponent: Int = 6, maximumDelay: TimeInterval = 60) {
        self.maximumExponent = max(0, maximumExponent)
        self.maximumDelay = max(1, maximumDelay)
    }

    func delay(attempt: Int, jitter: Double) -> TimeInterval {
        let exponent = min(max(attempt, 0), maximumExponent)
        let exponential = min(pow(2, Double(exponent)), maximumDelay)
        let boundedJitter = min(max(jitter, 0), 1)
        return min(maximumDelay, exponential * (0.8 + 0.4 * boundedJitter))
    }
}

struct CompanionConnectionFence {
    private(set) var generation: UUID?

    mutating func begin() -> UUID {
        let value = UUID()
        generation = value
        return value
    }

    mutating func invalidate() {
        generation = nil
    }

    func accepts(_ candidate: UUID) -> Bool {
        generation == candidate
    }
}
