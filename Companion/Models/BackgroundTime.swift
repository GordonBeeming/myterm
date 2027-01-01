import UIKit

/// Background time from UIKit for the connection's grace period. iOS ends an app that keeps the
/// time past its expiry, so the expiry handler gives it back itself, after the scene starts its
/// teardown.
@MainActor
final class UIKitBackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    static func begin(_ expired: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let time = UIKitBackgroundTime()
        time.identifier = UIApplication.shared.beginBackgroundTask(withName: "Keep the terminal connected") {
            MainActor.assumeIsolated {
                expired()
                time.end()
            }
        }
        return { time.end() }
    }

    private func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
