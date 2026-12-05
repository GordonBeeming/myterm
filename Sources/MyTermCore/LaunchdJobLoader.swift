import Foundation

/// Loads a launchd job after it was booted out, riding out the moments launchd still holds the old
/// one. A bootstrap in that window fails with an I/O error and leaves the job unloaded, which for a
/// server means no frontend and an orphaned owner.
public struct LaunchdJobLoader {
    public struct Output {
        public let status: Int32
        public let output: String

        public init(status: Int32, output: String) {
            self.status = status
            self.output = output
        }
    }

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    public typealias Run = ([String]) throws -> Output

    /// How long to wait before each retry of a bootstrap that launchd refused for being too early.
    static let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2]
    /// Polls of `launchctl print` while waiting for a booted-out job to disappear, 5 s in all.
    static let goneChecks = 50
    static let goneInterval: TimeInterval = 0.1

    private let run: Run
    private let sleep: (TimeInterval) -> Void

    public init(run: @escaping Run, sleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) {
        self.run = run
        self.sleep = sleep
    }

    /// - Parameter afterBootout: Wait for `target` to disappear first. Skip it for a job that was
    ///   never loaded, where there is nothing to wait for.
    public func bootstrap(domain: String, plist: String, target: String, afterBootout: Bool) throws {
        if afterBootout { waitUntilGone(target) }
        var attempt = 0
        while true {
            let result = try run(["bootstrap", domain, plist])
            if result.status == 0 { return }
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            guard Self.isTooEarly(result), attempt < Self.retryDelays.count else {
                throw Failure(message: detail.isEmpty ? "launchctl bootstrap failed (\(result.status))." : detail)
            }
            sleep(Self.retryDelays[attempt])
            attempt += 1
        }
    }

    /// Bounded: a job that never goes away is left to the bootstrap, which then reports why.
    private func waitUntilGone(_ target: String) {
        for _ in 0..<Self.goneChecks {
            // A failed print means launchd no longer knows the job.
            if let result = try? run(["print", target]), result.status != 0 { return }
            sleep(Self.goneInterval)
        }
    }

    private static func isTooEarly(_ result: Output) -> Bool {
        result.status == 5 || result.status == 37
            || result.output.contains("Input/output error") || result.output.contains("already bootstrapped")
            || result.output.contains("Operation already in progress")
    }
}
