//
//  MacTerminalView+MetalPresentation.swift
//
//  Makes sure a frame requested from Metal reaches the screen. The display-stall
//  watchdog guarantees the view asks for a frame; this guarantees the frame is
//  shown, and rebuilds the Metal view when its layer has stopped showing frames.
//
#if os(macOS) && canImport(MetalKit)
import Foundation
import AppKit
import MetalKit
#if canImport(os)
import os
#endif

extension TerminalView {
    /// How long a requested Metal frame may go without reaching the screen
    /// before the layer is treated as dead. Matches `displayStallTimeout`.
    static var metalPresentTimeout: TimeInterval { 2.0 }

    /// Rebuilds that still show nothing before the pane gives up on Metal.
    static var metalRebuildsBeforeFallback: Int { 2 }

    enum MetalPresentStallAction: Equatable {
        /// Nothing is owed, or Metal is right not to draw: a hidden view and an
        /// open synchronized window each have their own repaint guarantee.
        case none
        case rebuild
        case fallBackToCoreGraphics
    }

    /// A frame was requested from Metal. Arms one timer for any number of
    /// requests; a presented frame cancels it. Safe to call from any thread.
    func noteMetalFrameRequested() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.noteMetalFrameRequested() }
            return
        }
        guard metalView != nil, metalPresentWatchdog == nil else { return }
        metalPresentGeneration &+= 1
        let generation = metalPresentGeneration
        let item = DispatchWorkItem { [weak self] in
            self?.fireMetalPresentWatchdog(generation: generation)
        }
        metalPresentWatchdog = item
        if let metalPresentScheduler {
            metalPresentScheduler(item)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.metalPresentTimeout, execute: item)
        }
    }

    /// Main thread. Metal reported that a frame reached the screen, so the layer
    /// is alive and nothing is owed.
    func metalFramePresented() {
        if metalPresentWatchdog != nil {
            SyncDebug.log("metal frame presented; present watchdog settled")
        }
        metalPresentWatchdog?.cancel()
        metalPresentWatchdog = nil
        metalUnpresentedRebuilds = 0
    }

    /// Main thread. What a fired presentation timer should do.
    func metalPresentStallAction() -> MetalPresentStallAction {
        guard metalView != nil, metalDrawAllowed else { return .none }
        // A pane that is hidden or clipped away inside a visible window can
        // legitimately present nothing, and a rebuild would not change that.
        guard window != nil, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return .none }
        if metalUnpresentedRebuilds >= Self.metalRebuildsBeforeFallback {
            return .fallBackToCoreGraphics
        }
        return .rebuild
    }

    /// Main thread.
    func fireMetalPresentWatchdog(generation: Int) {
        // A timer that was cancelled or replaced after it fired must not act for
        // the one that replaced it.
        guard generation == metalPresentGeneration, metalPresentWatchdog != nil else { return }
        metalPresentWatchdog = nil

        let action = metalPresentStallAction()
        SyncDebug.log("metal present watchdog fired: action=\(action), rebuilds=\(metalUnpresentedRebuilds)")
        switch action {
        case .none:
            return
        case .rebuild:
            guard let window else { return }
#if canImport(os)
            os_log("SwiftTerm: Metal showed no frame for %.1fs; rebuilding the Metal view",
                   type: .error, Self.metalPresentTimeout)
#endif
            metalUnpresentedRebuilds += 1
            rebindMetalRendererToWindow(window)
            // The new layer starts with an empty row cache, so its first frame
            // repaints everything. Watch that frame too.
            noteMetalFrameRequested()
        case .fallBackToCoreGraphics:
            metalUnpresentedRebuilds = 0
            disableMetalRendererAfterRebindFailure(error: MetalPresentStallError())
        }
    }
}

struct MetalPresentStallError: Error, CustomStringConvertible {
    var description: String {
        "rebuilt Metal views still showed no frame"
    }
}
#endif
