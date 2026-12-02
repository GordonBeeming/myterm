import Darwin
import XCTest
@testable import MyTermPlatform

final class ForegroundProcessPollerTests: XCTestCase {
    private func sample(_ name: String?, _ pid: pid_t? = nil) -> ForegroundProcessSample {
        ForegroundProcessSample(name: name, pid: pid)
    }

    func testEmitsOnlyWhenTheSampleChanges() {
        let answers = Locked<[ForegroundProcessSample]>([
            .none, sample("vim", 5), sample("vim", 5), sample("vim", 6), sample("vim", 6), .none,
        ])
        let delivered = Locked<[ForegroundProcessSample]>([])
        let finished = expectation(description: "every answer consumed")
        finished.assertForOverFulfill = false
        let poller = ForegroundProcessPoller<Int>(
            interval: 0.05,
            snapshot: { 1 },
            lookup: { _ in
                let next = answers.mutate { $0.isEmpty ? nil : $0.removeFirst() }
                if answers.value.isEmpty { finished.fulfill() }
                return next ?? ForegroundProcessSample.none
            },
            onChange: { change in delivered.mutate { $0.append(change) } }
        )
        poller.start()
        wait(for: [finished], timeout: 5)
        // Let the last delivery hop land on main.
        let settled = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settled.fulfill() }
        wait(for: [settled], timeout: 2)
        poller.stop()

        // The leading .none matches the starting state and the repeats match their predecessor.
        XCTAssertEqual(delivered.value, [sample("vim", 5), sample("vim", 6), .none])
    }

    func testLookupRunsOffTheMainThreadAndSnapshotRunsOnIt() {
        let lookupThreads = Locked<[Bool]>([])
        let snapshotThreads = Locked<[Bool]>([])
        let ran = expectation(description: "looked up")
        ran.assertForOverFulfill = false
        let poller = ForegroundProcessPoller<Int>(
            interval: 0.05,
            snapshot: { snapshotThreads.mutate { $0.append(Thread.isMainThread) }; return 1 },
            lookup: { _ in
                lookupThreads.mutate { $0.append(Thread.isMainThread) }
                ran.fulfill()
                return ForegroundProcessSample(name: "x", pid: 1)
            },
            onChange: { _ in }
        )
        poller.start()
        wait(for: [ran], timeout: 5)
        poller.stop()
        XCTAssertFalse(lookupThreads.value.isEmpty)
        XCTAssertFalse(lookupThreads.value.contains(true))
        XCTAssertFalse(snapshotThreads.value.contains(false))
    }

    func testTicksNeverOverlapWhileALookupIsSlow() {
        let running = Locked(0)
        let peak = Locked(0)
        let calls = Locked(0)
        let enough = expectation(description: "a few lookups")
        enough.assertForOverFulfill = false
        let poller = ForegroundProcessPoller<Int>(
            interval: 0.05,
            snapshot: { 1 },
            lookup: { _ in
                let now = running.mutate { $0 += 1; return $0 }
                peak.mutate { $0 = max($0, now) }
                Thread.sleep(forTimeInterval: 0.2)
                running.mutate { $0 -= 1 }
                if calls.mutate({ $0 += 1; return $0 }) >= 3 { enough.fulfill() }
                return ForegroundProcessSample.none
            },
            onChange: { _ in }
        )
        poller.start()
        wait(for: [enough], timeout: 10)
        poller.stop()
        XCTAssertEqual(peak.value, 1)
    }

    func testLatestSampleIsNilUntilFirstLookupAndAfterStop() {
        let first = expectation(description: "first lookup")
        first.assertForOverFulfill = false
        let poller = ForegroundProcessPoller<Int>(
            interval: 0.05,
            snapshot: { 1 },
            lookup: { _ in first.fulfill(); return ForegroundProcessSample(name: "claude", pid: 9) },
            onChange: { _ in }
        )
        XCTAssertNil(poller.latestSample)
        poller.start()
        wait(for: [first], timeout: 5)
        let published = NSPredicate { _, _ in poller.latestSample != nil }
        wait(for: [XCTNSPredicateExpectation(predicate: published, object: nil)], timeout: 5)
        XCTAssertEqual(poller.latestSample, sample("claude", 9))
        poller.stop()
        XCTAssertNil(poller.latestSample)
    }

    func testNilSnapshotReportsNothingToLookAt() {
        let looked = Locked(0)
        let ticked = expectation(description: "snapshot asked")
        ticked.assertForOverFulfill = false
        let poller = ForegroundProcessPoller<Int>(
            interval: 0.05,
            snapshot: { ticked.fulfill(); return nil },
            lookup: { _ in looked.mutate { $0 += 1 }; return ForegroundProcessSample(name: "x", pid: 1) },
            onChange: { _ in XCTFail("nothing to report") }
        )
        poller.start()
        wait(for: [ticked], timeout: 5)
        poller.stop()
        XCTAssertEqual(looked.value, 0)
    }
}

final class ClaudeProcessVerdictCacheTests: XCTestCase {
    private func identity(_ pid: pid_t, sec: UInt64 = 1, usec: UInt64 = 2, name: String = "2.1.0") -> ClaudeProcessIdentity {
        ClaudeProcessIdentity(pid: pid, startSeconds: sec, startMicroseconds: usec, name: name)
    }

    private func ask(_ id: ClaudeProcessIdentity, cache: ClaudeProcessVerdictCache,
                     answer: Bool = true, probes: Locked<Int>) -> Bool {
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
