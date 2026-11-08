import SwiftUI

/// A presentation-only bridge. Session creation and process lifetime remain with the caller.
@MainActor
public struct TerminalSessionView: NSViewRepresentable {
    private let session: any TerminalProcessSession
    private let isActive: Bool
    private let onFocused: (@MainActor () -> Void)?
    private let undoManager: UndoManager?

    /// `undoManager` answers Edit > Undo while the terminal has keyboard focus. A terminal has no
    /// text undo of its own, so without one the window swallows ⌘Z with an empty manager.
    public init(
        session: any TerminalProcessSession,
        isActive: Bool = true,
        onFocused: (@MainActor () -> Void)? = nil,
        undoManager: UndoManager? = nil
    ) {
        self.session = session
        self.isActive = isActive
        self.onFocused = onFocused
        self.undoManager = undoManager
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(session: session)
    }

    public func makeNSView(context: Context) -> NSView {
        context.coordinator.update(session: session, isActive: isActive)
        return TerminalSessionHostView(
            contentView: session.terminalView(),
            onFocused: onFocused,
            undoManager: undoManager
        )
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        let terminalView = session.terminalView()
        guard let host = nsView as? TerminalSessionHostView else {
            context.coordinator.update(session: session, isActive: isActive)
            return
        }

        let shouldDeactivatePreviousSession = context.coordinator.isSessionHosted(by: host)
        host.update(contentView: terminalView, onFocused: onFocused)
        host.hostedUndoManager = undoManager
        context.coordinator.update(
            session: session,
            isActive: isActive,
            shouldDeactivatePreviousSession: shouldDeactivatePreviousSession
        )
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.deactivate()
    }

    @MainActor
    public final class Coordinator {
        private var session: any TerminalProcessSession

        fileprivate init(session: any TerminalProcessSession) {
            self.session = session
        }

        fileprivate func update(
            session updatedSession: any TerminalProcessSession,
            isActive: Bool,
            shouldDeactivatePreviousSession: Bool = true
        ) {
            if session !== updatedSession {
                if shouldDeactivatePreviousSession {
                    session.setPaneActive(false)
                }
                session = updatedSession
            }
            session.setPaneActive(isActive)
        }

        fileprivate func deactivate() {
            session.setPaneActive(false)
        }

        fileprivate func isSessionHosted(by host: TerminalSessionHostView) -> Bool {
            host.owns(session.terminalView())
        }
    }
}

@MainActor
final class TerminalSessionHostView: NSView, NSMenuItemValidation {
    private var contentView: NSView
    var onFocused: (@MainActor () -> Void)?
    /// The manager Edit > Undo and Redo act on while the hosted terminal is first responder.
    /// The terminal view itself does not answer `undo:`, so the responder chain reaches this host.
    var hostedUndoManager: UndoManager?
    private var firstResponderObservation: NSKeyValueObservation?
    private var wasFirstResponder = false

    init(
        contentView: NSView,
        onFocused: (@MainActor () -> Void)? = nil,
        undoManager: UndoManager? = nil
    ) {
        self.contentView = contentView
        self.onFocused = onFocused
        self.hostedUndoManager = undoManager
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        contentView.autoresizingMask = []
        addSubview(contentView)
    }

    func update(contentView updatedContentView: NSView, onFocused: (@MainActor () -> Void)?) {
        self.onFocused = onFocused
        guard contentView !== updatedContentView else { return }

        let previousContentView = contentView
        let ownsPreviousContentView = previousContentView.superview === self
        let shouldTransferFocus = ownsPreviousContentView
            && window?.firstResponder === previousContentView
        if ownsPreviousContentView {
            previousContentView.removeFromSuperview()
        }
        contentView = updatedContentView
        contentView.autoresizingMask = []
        addSubview(contentView)
        needsLayout = true

        if shouldTransferFocus {
            wasFirstResponder = false
            window?.makeFirstResponder(contentView)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    func owns(_ view: NSView) -> Bool {
        contentView === view && view.superview === self
    }

    override var undoManager: UndoManager? {
        hostedUndoManager ?? super.undoManager
    }

    @objc func undo(_ sender: Any?) {
        hostedUndoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        hostedUndoManager?.redo()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)):
            guard let hostedUndoManager else { return false }
            menuItem.title = hostedUndoManager.undoMenuItemTitle
            return hostedUndoManager.canUndo
        case #selector(redo(_:)):
            guard let hostedUndoManager else { return false }
            menuItem.title = hostedUndoManager.redoMenuItemTitle
            return hostedUndoManager.canRedo
        default:
            return menuItem.action.map { responds(to: $0) } ?? false
        }
    }

    override func layout() {
        super.layout()
        contentView.frame = NSRect(
            origin: .zero,
            size: NSSize(width: max(1, bounds.width), height: max(1, bounds.height))
        )
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        firstResponderObservation = window?.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.reportFirstResponderIfNeeded()
            }
        }
    }

    private func reportFirstResponderIfNeeded() {
        let isFirstResponder = window?.firstResponder === contentView
        defer { wasFirstResponder = isFirstResponder }
        guard isFirstResponder, !wasFirstResponder else { return }
        onFocused?()
    }
}
