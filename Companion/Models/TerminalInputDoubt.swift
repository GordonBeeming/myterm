import Foundation

/// Whether a dropped connection may have taken typed input with it.
///
/// The server acknowledges no input, so input counts as unconfirmed until output arrives after the
/// send has finished: a server that is still answering has taken what was sent before.
struct TerminalInputDoubt {
    static let message = "Some input may not have reached this terminal before it disconnected. "
        + "Check the shell before sending it again."
    /// A shorter gap to the same shell is a blip that loses nothing worth mentioning.
    static let grace: Duration = .seconds(5)

    private var sending = 0
    private var unconfirmed = false
    private var shellPID: UInt32?
    private var droppedAt: ContinuousClock.Instant?

    mutating func willSend() {
        sending += 1
        unconfirmed = true
    }

    mutating func didSend() { sending = max(0, sending - 1) }

    mutating func outputArrived() {
        // Output that arrives during an outage cannot be from after the drop was noticed.
        if sending == 0, droppedAt == nil { unconfirmed = false }
    }

    /// Only the first drop counts: a retry that fails is still the same outage.
    mutating func dropped(at now: ContinuousClock.Instant = .now) {
        if droppedAt == nil { droppedAt = now }
    }

    /// - Returns: Whether the person should be told to check the shell.
    mutating func attached(shellPID: UInt32, at now: ContinuousClock.Instant = .now) -> Bool {
        let replaced = self.shellPID.map { $0 != shellPID } ?? false
        let long = droppedAt.map { $0.duration(to: now) >= Self.grace } ?? false
        let warns = unconfirmed && (replaced || long)
        self.shellPID = shellPID
        droppedAt = nil
        // A screen from the server is shown now, so what was in doubt has been dealt with.
        unconfirmed = false
        return warns
    }
}
