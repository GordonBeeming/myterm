import Darwin
import XCTest
@testable import MyTermPlatform

final class ClaudeProcessVerdictCacheTests: XCTestCase {
    private func identity(_ pid: pid_t, sec: UInt64 = 1, usec: UInt64 = 2, name: String = "2.1.0") -> ClaudeProcessIdentity {
        ClaudeProcessIdentity(pid: pid, startSeconds: sec, startMicroseconds: usec, name: name)
    }

    private func ask(_ id: ClaudeProcessIdentity, cache: ClaudeProcessVerdictCache,
                     answer: Bool? = true, probes: Locked<Int>) -> Bool {
        ClaudeProcessConfiguration.isClaudeProcess(identity: id, cache: cache) { _ in
            probes.mutate { $0 += 1 }
            return answer
        }
    }

    func testSameIdentityHitsTheCache() {
        let cache = ClaudeProcessVerdictCache()
        let probes = Locked(0)
        XCTAssertTrue(ask(identity(10), cache: cache, probes: probes))
        XCTAssertTrue(ask(identity(10), cache: cache, answer: false, probes: probes))
        XCTAssertEqual(probes.value, 1)
    }

    func testAnUnreadableProcessIsAskedAgainRatherThanCachedAsNotClaude() {
        let cache = ClaudeProcessVerdictCache()
        let probes = Locked(0)
        XCTAssertFalse(ask(identity(10), cache: cache, answer: nil, probes: probes))
        XCTAssertEqual(cache.count, 0)
        XCTAssertTrue(ask(identity(10), cache: cache, answer: true, probes: probes))
        XCTAssertTrue(ask(identity(10), cache: cache, answer: nil, probes: probes))
        XCTAssertEqual(probes.value, 2, "the readable answer is cached, the unreadable one never was")
    }

    func testNegativeVerdictIsCachedToo() {
        let cache = ClaudeProcessVerdictCache()
        let probes = Locked(0)
        XCTAssertFalse(ask(identity(10), cache: cache, answer: false, probes: probes))
        XCTAssertFalse(ask(identity(10), cache: cache, answer: true, probes: probes))
        XCTAssertEqual(probes.value, 1)
    }

    func testNewStartTimeOrNameMisses() {
        let cache = ClaudeProcessVerdictCache()
        let probes = Locked(0)
        _ = ask(identity(10), cache: cache, probes: probes)
        _ = ask(identity(10, sec: 9), cache: cache, probes: probes)
        _ = ask(identity(10, sec: 9, usec: 3), cache: cache, probes: probes)
        _ = ask(identity(10, sec: 9, usec: 3, name: "9.9.9"), cache: cache, probes: probes)
        XCTAssertEqual(probes.value, 4)
        XCTAssertEqual(cache.count, 1, "a pid holds one entry, so a reused pid replaces the old one")
    }

    func testCapacityIsBoundedAndGoneProcessesGoFirst() {
        let alive = Locked<Set<pid_t>>(Set(1...5))
        let cache = ClaudeProcessVerdictCache(capacity: 4, isAlive: { alive.value.contains($0) })
        let probes = Locked(0)
        for pid in pid_t(1)...pid_t(4) { _ = ask(identity(pid), cache: cache, probes: probes) }
        alive.mutate { $0.remove(2) }
        _ = ask(identity(5), cache: cache, probes: probes)
        XCTAssertEqual(cache.count, 4)
        // 2 was gone, so it went; 1 survives and still hits.
        _ = ask(identity(1), cache: cache, probes: probes)
        XCTAssertEqual(probes.value, 5)
        _ = ask(identity(2), cache: cache, probes: probes)
        XCTAssertEqual(probes.value, 6)
    }

    func testLeastRecentlyUsedGoesWhenEveryoneIsAlive() {
        let cache = ClaudeProcessVerdictCache(capacity: 3, isAlive: { _ in true })
        let probes = Locked(0)
        for pid in pid_t(1)...pid_t(3) { _ = ask(identity(pid), cache: cache, probes: probes) }
        _ = ask(identity(1), cache: cache, probes: probes) // refresh 1
        _ = ask(identity(4), cache: cache, probes: probes) // evicts 2
        XCTAssertEqual(cache.count, 3)
        let before = probes.value
        _ = ask(identity(1), cache: cache, probes: probes)
        XCTAssertEqual(probes.value, before)
        _ = ask(identity(2), cache: cache, probes: probes)
        XCTAssertEqual(probes.value, before + 1)
    }

    func testStaysWithinDefaultCapacityUnderChurn() {
        let cache = ClaudeProcessVerdictCache(isAlive: { _ in true })
        let probes = Locked(0)
        for pid in 1...1_000 { _ = ask(identity(pid_t(pid)), cache: cache, probes: probes) }
        XCTAssertEqual(cache.count, ClaudeProcessVerdictCache.defaultCapacity)
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    @discardableResult func mutate<R>(_ body: (inout Value) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&stored)
    }
}
