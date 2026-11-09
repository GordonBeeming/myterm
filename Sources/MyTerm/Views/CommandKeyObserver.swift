import AppKit
import Observation

/// Reports while the Command key is held on its own, so the sidebar can show which number each
/// workspace answers to. Any other modifier alongside ⌘ hides the hints again, because those chords
/// do something else.
@MainActor
@Observable
final class CommandKeyObserver {
    /// The Mac setting that shows the number badges. Off by default, so the sidebar does not
    /// change each time ⌘ is pressed for another shortcut.
    static let showsWorkspaceNumbersKey = "showsWorkspaceNumbersWhileCommandHeld"

    private(set) var isCommandHeldAlone = false
    @ObservationIgnored private let lifecycle = LocalEventMonitorLifecycle()
    @ObservationIgnored private var resignObserver: NSObjectProtocol?

    static func isCommandAlone(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.command, .shift, .option, .control, .function]) == [.command]
    }

    func start() {
        lifecycle.start {
            NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    self?.isCommandHeldAlone = Self.isCommandAlone(event.modifierFlags)
                }
                return event
            }
        }
        // The release is not delivered when it happens in another app.
        guard resignObserver == nil else { return }
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.isCommandHeldAlone = false }
        }
    }

    func stop() {
        lifecycle.stop { NSEvent.removeMonitor($0) }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        isCommandHeldAlone = false
    }
}
