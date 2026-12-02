import Darwin
import XCTest
@testable import MyTermPlatform

final class ProcessWorkingDirectoryPollerTests: XCTestCase {
    func testProcessProviderReadsCurrentWorkingDirectory() {
        let provider = MacOSProcessWorkingDirectoryProvider()

        let actualDirectory = provider.workingDirectory(for: getpid())
        let expectedDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .standardizedFileURL

        XCTAssertEqual(
            TerminalWorkingDirectoryNormalizer.normalize(actualDirectory),
            expectedDirectory
        )
    }

    func testProcessProviderRejectsInvalidProcessID() {
        XCTAssertNil(MacOSProcessWorkingDirectoryProvider().workingDirectory(for: -1))
    }

    func testPollerEmitsChangedDirectoryOnceAndDeduplicatesUnchangedValues() {
        let provider = StubProcessWorkingDirectoryProvider(values: ["/tmp/../workspace", "/workspace", "/workspace"])
        let changed = expectation(description: "working directory changed")
        let directories = LockedDirectories()

        let poller = ProcessWorkingDirectoryPoller(
            processID: getpid(),
            provider: provider,
            interval: 0.1
        ) { directory in
            directories.append(directory)
            changed.fulfill()
        }

        poller.start(initialDirectory: URL(fileURLWithPath: "/tmp"))
        wait(for: [changed], timeout: 1)
        poller.stop()

        XCTAssertEqual(directories.values, [URL(fileURLWithPath: "/workspace")])
    }

    func testPollerStopsWithoutEmittingLaterValues() {
        let provider = StubProcessWorkingDirectoryProvider(values: ["/workspace"])
        let changed = expectation(description: "first working directory change")
        let laterValueObserved = expectation(description: "no later working directory change")
        laterValueObserved.isInverted = true
        let directories = LockedDirectories()

        let poller = ProcessWorkingDirectoryPoller(
            processID: getpid(),
            provider: provider,
            interval: 0.1
        ) { directory in
            if directories.append(directory) == 1 {
                changed.fulfill()
            } else {
                laterValueObserved.fulfill()
            }
        }

        poller.start(initialDirectory: URL(fileURLWithPath: "/tmp"))
        wait(for: [changed], timeout: 1)
        poller.stop()

        provider.enqueue("/later")
        wait(for: [laterValueObserved], timeout: 0.25)

        XCTAssertEqual(directories.values, [URL(fileURLWithPath: "/workspace")])
    }
}

private final class LockedDirectories: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValues: [URL] = []

    var values: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storedValues
    }

    @discardableResult
    func append(_ value: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        storedValues.append(value)
        return storedValues.count
    }
}

private final class StubProcessWorkingDirectoryProvider: ProcessWorkingDirectoryProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String?]

    init(values: [String?]) {
        self.values = values
    }

    func enqueue(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        values.append(value)
    }

    func workingDirectory(for processID: pid_t) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !values.isEmpty else { return nil }
        return values.removeFirst()
    }
}
