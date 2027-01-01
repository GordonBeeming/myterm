import Darwin
import XCTest
@testable import MyTermPlatform

final class ForegroundProcessPollerOfflineTests: XCTestCase {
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
