import Foundation

/// What this Mac calls itself to other devices.
enum DeviceName {
    static var current: String? {
        #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
        // A test run's captures are published, so the computer's own name stays out of them.
        "Test Mac"
        #else
        Host.current().localizedName
        #endif
    }
}
