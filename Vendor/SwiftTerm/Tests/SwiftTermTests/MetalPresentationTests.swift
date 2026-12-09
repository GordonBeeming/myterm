import Foundation
import Testing
#if os(macOS) && canImport(MetalKit)
import AppKit
import MetalKit
@testable import SwiftTerm

/// Stands in for the real rebuild, which needs the package's shader resource
/// that `swift test` cannot load. Swaps in a bare MTKView the way the real
/// rebind swaps in a fresh layer.
private final class RecordingTerminalView: TerminalView {
    var rebuilds = 0

    override func rebindMetalRendererToWindow(_ targetWindow: NSWindow) {
        rebuilds += 1
        metalView?.removeFromSuperview()
        let fresh = MTKView(frame: bounds)
        addSubview(fresh)
        metalView = fresh
    }
}

/// Covers the guarantee that a frame requested from Metal reaches the screen: a
/// layer that stops showing frames is rebuilt, and a pane whose rebuilt layers
/// still show nothing falls back to CoreGraphics instead of staying frozen.
@MainActor
final class MetalPresentationTests {
    private var window: NSWindow?

    /// A view that renders through a (bare) Metal view in an offscreen window,
    /// with the presentation timer replaced by a list the test fires by hand.
    private func makeMetalView() -> (RecordingTerminalView, () -> [DispatchWorkItem]) {
        let frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let view = RecordingTerminalView(frame: frame)
        window.contentView?.addSubview(view)
        self.window = window
        let metalView = MTKView(frame: view.bounds)
        view.addSubview(metalView)
        view.metalView = metalView
        var timers: [DispatchWorkItem] = []
        view.metalPresentScheduler = { timers.append($0) }
        // An offscreen window reports itself occluded; this stands in for one on
        // screen. Becoming visible repaints, so settle that frame to start clean.
        view.setDisplayVisible(true)
        view.metalFramePresented()
        timers.removeAll()
        return (view, { timers })
    }

    @Test func testRequestsShareOneTimerAndAPresentedFrameSettlesIt() {
        let (view, timers) = makeMetalView()
        view.requestMetalDisplay()
        view.requestMetalDisplay()
        #expect(timers().count == 1)
        #expect(view.metalPresentWatchdog != nil)

        view.metalUnpresentedRebuilds = 1
        view.metalFramePresented()
        #expect(view.metalPresentWatchdog == nil)
        #expect(view.metalUnpresentedRebuilds == 0)

        view.requestMetalDisplay()
        #expect(timers().count == 2)
    }

    @Test func testAFrameThatNeverReachesTheScreenRebuildsTheMetalView() {
        let (view, timers) = makeMetalView()
        let stalled = view.metalView
        view.requestMetalDisplay()

        view.fireMetalPresentWatchdog(generation: view.metalPresentGeneration)

        #expect(view.rebuilds == 1)
        #expect(view.metalView != nil)
        #expect(view.metalView !== stalled)
        #expect(stalled?.superview == nil)
        #expect(view.metalUnpresentedRebuilds == 1)
        // The rebuilt layer's first frame is watched too.
        #expect(timers().count == 2)
        #expect(view.metalPresentWatchdog != nil)
    }

    @Test func testRebuiltLayersThatStillShowNothingFallBackToCoreGraphics() {
        let (view, _) = makeMetalView()
        view.requestMetalDisplay()
        for _ in 0..<TerminalView.metalRebuildsBeforeFallback {
            view.fireMetalPresentWatchdog(generation: view.metalPresentGeneration)
            #expect(view.metalView != nil)
        }
        #expect(view.rebuilds == TerminalView.metalRebuildsBeforeFallback)

        view.fireMetalPresentWatchdog(generation: view.metalPresentGeneration)

        #expect(view.rebuilds == TerminalView.metalRebuildsBeforeFallback)
        #expect(view.metalView == nil)
        #expect(!view.isUsingMetalRenderer)
        #expect(view.metalUnpresentedRebuilds == 0)
    }

    @Test func testAHiddenViewIsNotRebuilt() {
        let (view, _) = makeMetalView()
        let metalView = view.metalView
        view.requestMetalDisplay()
        view.setDisplayVisible(false)

        view.fireMetalPresentWatchdog(generation: view.metalPresentGeneration)

        #expect(view.metalView === metalView)
        #expect(view.metalUnpresentedRebuilds == 0)
        #expect(view.metalPresentWatchdog == nil)
    }

    @Test func testAViewHiddenInsideAVisibleWindowIsNotRebuilt() {
        let (view, _) = makeMetalView()
        let metalView = view.metalView
        view.requestMetalDisplay()
        view.isHidden = true

        #expect(view.metalPresentStallAction() == .none)
        view.fireMetalPresentWatchdog(generation: view.metalPresentGeneration)
        #expect(view.metalView === metalView)
    }

    @Test func testAnOpenSynchronizedWindowIsNotTreatedAsADeadLayer() {
        let (view, _) = makeMetalView()
        view.requestMetalDisplay()
        view.metalFrameSubmitted()
        view.terminal.feed(text: "\u{1b}[?2026h")

        #expect(view.metalPresentStallAction() == .none)
        view.terminal.feed(text: "\u{1b}[?2026l")
    }

    @Test func testAStaleTimerDoesNotActForTheOneThatReplacedIt() {
        let (view, _) = makeMetalView()
        let metalView = view.metalView
        view.requestMetalDisplay()
        let stale = view.metalPresentGeneration
        view.metalFramePresented()
        view.requestMetalDisplay()

        view.fireMetalPresentWatchdog(generation: stale)

        #expect(view.metalView === metalView)
        #expect(view.metalPresentWatchdog != nil)
    }
}
#endif
