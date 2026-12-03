import AppKit
import SwiftUI

enum DoubleClickInteraction {
    static func isDoubleClick(
        clickCount: Int,
        eventWindowNumber: Int,
        viewWindowNumber: Int?,
        locationInView: NSPoint,
        viewBounds: NSRect
    ) -> Bool {
        clickCount == 2
            && viewWindowNumber == eventWindowNumber
            && viewBounds.contains(locationInView)
    }
}

private struct DoubleClickTargetBounds<ID: Hashable>: PreferenceKey {
    static var defaultValue: [ID: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [ID: Anchor<CGRect>], nextValue: () -> [ID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

extension View {
    /// Marks this view as the double-click target for `id`, resolved by an `onDoubleClickTarget`
    /// further out.
    func doubleClickTarget<ID: Hashable>(_ id: ID) -> some View {
        anchorPreference(key: DoubleClickTargetBounds<ID>.self, value: .bounds) { [id: $0] }
    }

    /// Reports a double-click on any marked target inside this view. A SwiftUI tap gesture on a
    /// draggable sidebar row keeps the drag from ever starting, so the click is read from AppKit's
    /// event stream instead, and passed on untouched so selection and dragging still see it.
    func onDoubleClickTarget<ID: Hashable>(perform action: @escaping (ID) -> Void) -> some View {
        overlayPreferenceValue(DoubleClickTargetBounds<ID>.self) { bounds in
            GeometryReader { geometry in
                let frames = bounds.mapValues { geometry[$0] }
                DoubleClickHandler { location in
                    guard let id = MiddleClickInteraction.target(at: location, in: frames) else { return }
                    action(id)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private struct DoubleClickHandler: NSViewRepresentable {
    let clickedAt: (CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(clickedAt: clickedAt) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.startMonitoring(view: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.clickedAt = clickedAt
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }

    @MainActor
    final class Coordinator {
        var clickedAt: (CGPoint) -> Void
        private weak var view: NSView?
        private let monitorLifecycle = LocalEventMonitorLifecycle()

        init(clickedAt: @escaping (CGPoint) -> Void) { self.clickedAt = clickedAt }

        func startMonitoring(view: NSView) {
            self.view = view
            monitorLifecycle.start {
                NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    MainActor.assumeIsolated {
                        guard let self, let view = self.view, !view.isHiddenOrHasHiddenAncestor else { return }
                        let location = view.convert(event.locationInWindow, from: nil)
                        guard DoubleClickInteraction.isDoubleClick(
                            clickCount: event.clickCount,
                            eventWindowNumber: event.windowNumber,
                            viewWindowNumber: view.window?.windowNumber,
                            locationInView: location,
                            viewBounds: view.visibleRect
                        ) else { return }
                        let bounds = view.bounds
                        let x = location.x - bounds.minX
                        let y = view.isFlipped ? location.y - bounds.minY : bounds.maxY - location.y
                        self.clickedAt(CGPoint(x: x, y: y))
                    }
                    return event
                }
            }
        }

        func stopMonitoring() {
            monitorLifecycle.stop { NSEvent.removeMonitor($0) }
            view = nil
        }
    }
}
