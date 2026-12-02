import Darwin
import Foundation

/// Who is in front of a pane's shell: the foreground process's name and the pid that owns it.
struct ForegroundProcessSample: Equatable, Sendable {
    var name: String?
    var pid: pid_t?

    static let none = ForegroundProcessSample(name: nil, pid: nil)
}

/// Asks the kernel who holds a pane's terminal, without keeping the main thread busy.
///
/// Every pane asks twice a second, and each ask can cost several syscalls (more for a Claude pane,
/// which reads the process's arguments). Run on the main thread that adds up across a window full
/// of panes, so the lookup runs on a utility queue. Only reading the pane's state and delivering a
/// change touch the main queue, and a tick never starts while the previous one is unfinished, so a
/// slow lookup cannot pile up work.
final class ForegroundProcessPoller<Input: Sendable>: @unchecked Sendable {
    /// Runs on the main queue. Nil means there is nothing to look at, such as a pane that stopped.
    typealias Snapshot = @Sendable () -> Input?
    /// Runs on the polling queue, never on the main thread.
    typealias Lookup = @Sendable (Input) -> ForegroundProcessSample
    /// Runs on the main queue, and only when the sample differs from the one delivered before.
    typealias ChangeHandler = @Sendable (ForegroundProcessSample) -> Void

    private let interval: TimeInterval
    private let snapshot: Snapshot
    private let lookup: Lookup
    private let onChange: ChangeHandler
    private let mainQueue: DispatchQueue
    private let queue = DispatchQueue(label: "com.gordonbeeming.myterm.terminal-foreground-process", qos: .utility)

    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var isStopped = false
    private var isTickInFlight = false
    private var lastDelivered = ForegroundProcessSample.none
    private var latest: ForegroundProcessSample?

    init(
        interval: TimeInterval = 0.5,
        mainQueue: DispatchQueue = .main,
        snapshot: @escaping Snapshot,
        lookup: @escaping Lookup,
        onChange: @escaping ChangeHandler
    ) {
        self.interval = max(interval, 0.05)
        self.mainQueue = mainQueue
        self.snapshot = snapshot
        self.lookup = lookup
        self.onChange = onChange
    }

    /// The most recent lookup, or nil until the first one finishes (and after `stop`). Lets callers
    /// that used to ask the kernel themselves read the answer the poll already has.
    var latestSample: ForegroundProcessSample? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func start() {
        lock.lock()
        defer { lock.unlock() }
        guard timer == nil, !isStopped else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        lock.lock()
        isStopped = true
        latest = nil
        let timer = self.timer
        self.timer = nil
        lock.unlock()
        timer?.cancel()
    }

    private func tick() {
        lock.lock()
        guard !isStopped, !isTickInFlight else {
            lock.unlock()
            return
        }
        isTickInFlight = true
        lock.unlock()

        mainQueue.async { [self] in
            let input = snapshot()
            queue.async { [self] in
                finish(input.map(lookup) ?? .none)
            }
        }
    }

    private func finish(_ sample: ForegroundProcessSample) {
        lock.lock()
        isTickInFlight = false
        guard !isStopped else {
            lock.unlock()
            return
        }
        latest = sample
        let changed = sample != lastDelivered
        if changed { lastDelivered = sample }
        lock.unlock()

        guard changed else { return }
        mainQueue.async { [self] in
            // A stop that lands between the lookup and this hop must not deliver a stale change.
            lock.lock()
            let stopped = isStopped
            lock.unlock()
            guard !stopped else { return }
            onChange(sample)
        }
    }
}
