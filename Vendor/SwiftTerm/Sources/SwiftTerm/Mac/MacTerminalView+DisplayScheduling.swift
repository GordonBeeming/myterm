//
//  MacTerminalView+DisplayScheduling.swift
//
//  Decides when a macOS TerminalView repaints: never while it can't be seen,
//  and on the display's refresh rather than on a private timer per view.
//
#if os(macOS)
import Foundation
import AppKit
import QuartzCore

/// Drives one repaint per request from the display's vsync. The link stays
/// paused between requests, so an idle pane costs nothing, and every pane on
/// the same display paints in the same frame.
///
/// CADisplayLink retains its target, so the view talks to this proxy instead of
/// being the target itself; `invalidate()` breaks the proxy/link cycle.
@available(macOS 14, *)
final class TerminalDisplayLinkDriver: NSObject {
    private var link: CADisplayLink?
    private var onFrame: (() -> Void)?

    init(view: NSView, onFrame: @escaping () -> Void) {
        self.onFrame = onFrame
        super.init()
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func requestFrame() {
        link?.isPaused = false
    }

    @objc private func frame(_ link: CADisplayLink) {
        link.isPaused = true
        onFrame?()
    }

    func invalidate() {
        link?.invalidate()
        link = nil
        onFrame = nil
    }
}

extension TerminalView {
    /// Interval below which accessibility notifications are dropped while
    /// VoiceOver is off. Nothing consumes them then, yet each post walks the
    /// accessibility tree for the whole view.
    static var accessibilityNotificationMinIntervalNs: UInt64 { 500_000_000 }

    /// Safe to read from any thread.
    var isDisplayVisible: Bool {
        displayVisibilityLock.lock()
        defer { displayVisibilityLock.unlock() }
        return displayVisible
    }

    /// When the view is hidden, records that a repaint is owed and makes sure no
    /// timer stays armed for it. Returns true when the caller must not paint.
    ///
    /// Safe to call from any thread.
    func deferDisplayIfHidden() -> Bool {
        displayVisibilityLock.lock()
        let hidden = !displayVisible
        if hidden {
            displayOwedWhileHidden = true
        }
        displayVisibilityLock.unlock()
        if hidden {
            // Without this the watchdog would force a full redraw every
            // displayStallTimeout for a view nobody is looking at.
            disarmDisplayStallWatchdog()
        }
        return hidden
    }

    /// Main thread. Applies a visibility change and, on the way to visible,
    /// pays back any repaint that was skipped while hidden.
    func setDisplayVisible(_ visible: Bool) {
        displayVisibilityLock.lock()
        let changed = displayVisible != visible
        displayVisible = visible
        displayVisibilityLock.unlock()
        guard changed else { return }

        if !visible {
            // A frame that was already requested will find the view hidden and
            // settle itself, but the display link is dropped on a window change,
            // so release the gate here or later requests would coalesce into a
            // frame that never comes.
            if pendingDisplay {
                pendingDisplay = false
                displayVisibilityLock.lock()
                displayOwedWhileHidden = true
                displayVisibilityLock.unlock()
            }
            disarmDisplayStallWatchdog()
            return
        }

        displayVisibilityLock.lock()
        let owed = displayOwedWhileHidden
        displayOwedWhileHidden = false
        displayVisibilityLock.unlock()
        guard owed else { return }

        terminal.updateFullScreen()
        updateDisplay()
        if terminal.synchronizedOutputActive {
            // updateDisplay skips while a synchronized window is open; keep the
            // guarantee that a repaint still arrives if its end is lost.
            armDisplayStallWatchdog()
        }
    }

    /// Main thread. Recomputes visibility from the window.
    func refreshDisplayVisibility() {
        let visible: Bool
        if let window {
            visible = window.occlusionState.contains(.visible) && !window.isMiniaturized
        } else {
            visible = false
        }
        setDisplayVisible(visible)
    }

    /// Called whenever the view moves to a different window (or none).
    func observeWindowVisibility() {
        stopObservingWindowVisibility()
        // The link is bound to the screen of the window it was created in.
        tearDownDisplayLink()

        if let window {
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            displayVisibilityObservers = names.map { name in
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    self?.refreshDisplayVisibility()
                }
            }
        }
        refreshDisplayVisibility()
    }

    func stopObservingWindowVisibility() {
        for observer in displayVisibilityObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        displayVisibilityObservers.removeAll()
    }

    func tearDownDisplayLink() {
        if #available(macOS 14, *) {
            (displayLinkDriver as? TerminalDisplayLinkDriver)?.invalidate()
        }
        displayLinkDriver = nil
    }

    /// Asks for one repaint at the next frame. Safe to call from any thread.
    /// `pendingDisplay` stays set until `updateDisplay` runs, which is what
    /// coalesces repeated requests into this one frame.
    func scheduleDisplayFrame() {
        if let displayFrameScheduler {
            displayFrameScheduler { [weak self] in self?.runScheduledDisplay() }
            return
        }
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.scheduleDisplayFrame() }
            return
        }
        if #available(macOS 14, *), window != nil {
            if displayLinkDriver == nil {
                displayLinkDriver = TerminalDisplayLinkDriver(view: self) { [weak self] in
                    self?.runScheduledDisplay()
                }
            }
            (displayLinkDriver as? TerminalDisplayLinkDriver)?.requestFrame()
            return
        }
        // Without a display link, fall back to the frame-sized timer.
        DispatchQueue.main.asyncAfter(
            deadline: DispatchTime(uptimeNanoseconds: DispatchTime.now().uptimeNanoseconds + 16_670_000)
        ) { [weak self] in
            self?.runScheduledDisplay()
        }
    }

    /// Main thread. The body of a scheduled frame.
    func runScheduledDisplay() {
        // Another path (a keystroke echo, a stall recovery) may already have
        // painted and released the gate.
        guard pendingDisplay else { return }
        if deferDisplayIfHidden() {
            pendingDisplay = false
            return
        }
        updateDisplay()
    }

    func shouldPostAccessibilityNotifications() -> Bool {
        if NSWorkspace.shared.isVoiceOverEnabled {
            return true
        }
        let now = DispatchTime.now().uptimeNanoseconds
        if lastAccessibilityPostUptimeNs != 0,
           now >= lastAccessibilityPostUptimeNs,
           now - lastAccessibilityPostUptimeNs < Self.accessibilityNotificationMinIntervalNs {
            return false
        }
        lastAccessibilityPostUptimeNs = now
        return true
    }
}
#endif
