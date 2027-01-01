# SwiftTerm source provenance

This directory contains SwiftTerm from [v1.15.0](https://github.com/migueldeicaza/SwiftTerm/tree/v1.15.0), commit `dd2fb8ac5b861e7bf617c872895e338f38165648`. Its original [MIT license](LICENSE) is retained.

This is a library-focused source subset for MyTerm. The upstream `termcast` executable and its `swift-argument-parser` dependency are omitted because MyTerm links only the `SwiftTerm` library. SwiftTerm's library sources, fuzz target, documentation relevant to the retained library, and upstream test suite remain present.

The myterm additions provide a bounded, versioned terminal checkpoint and native view controls for remote presentation:

- `Terminal.exportCheckpoint()` and `Terminal.importCheckpoint(_:)` preserve emulator state for late attachment.
- `Terminal.exportBoundedCheckpoint()` exports the most recent history within checkpoint limits without trimming the live host. Its omission count lets a reconnecting UI report reduced visible history.
- Alternate-buffer checkpoints preserve the wider row storage that native non-reflowing resize keeps outside the current viewport, including offscreen image anchors. Normal history retains exact-width validation, and all retained cells count toward checkpoint limits.
- The macOS local process view exposes its process reference for the separately owned PTY adapter; the default local-process behavior remains available.
- `LocalProcess` can opt into `deliversTerminationAfterOutput` for the persistent helper. It joins process exit with PTY EOF and queued output delivery, preserves backpressure reads after shell exit, and bounds a descendant-held PTY by three seconds without received bytes. The default exit callback behavior stays unchanged.
- `TerminalImageRenderer` shares Apple image decoding, placement, cursor movement and checkpoint stripes between native views and the detached PTY host. `imageRenderingGeometry` exposes measured font cells, viewport and backing scale; `authoritativeImageGeometry` keeps an attached spectator consistent while native geometry changes are in flight. macOS image rasterization uses bitmap graphics contexts without a window or focus requirement.
- `BufferLine.isWrapped` is `public` to read, with an internal setter, so a host can join soft-wrapped rows into the same logical lines the search uses.
- `TerminalView.invalidateAfterCheckpointImport()` prepares native images and refreshes rendering after import.
- `sendsTerminalResponses`, `acceptsUserInput`, and `automaticallyResizesTerminal` separate the authoritative host from spectator views. They default to the original behavior.
- `resizeToFit()` reapplies the view's current geometry after it gains control.
- `TerminalViewDelegate.terminalResizeRequested` lets an asynchronous transport defer native and font-driven grid changes. `applyTerminalGeometry` applies the authoritative change without resetting terminal modes, and `fittedTerminalGeometry` calculates the requested native grid without mutating the emulator. The default delegate keeps immediate local resizing.
- On iOS, `usesIndependentViewport` lets a viewer follow output within its own visible height. `captureViewport()`, `restoreViewport(_:)`, and `followOutput()` preserve local reading intent across checkpoint imports. `onViewportChanged` and `onFollowOutputChanged` report local scrolling changes.
- On iOS, `insertTextFromAccessory(_:)` is public, so a host's own key bar can type printable keys through the same input path as SwiftTerm's accessory.
- On iOS, `pressesEnded(_:with:)` is `open`, so a host can tell the key releases it sends apart from output the terminal sends by itself.
- On iOS, `paste(_:)` sends the bracketed paste delimiters and the text in one `send(data:)`, so a host receives a paste as one input.
- On iOS, `replace(_:withText:)` is `@objc open`, so a host can tell the software keyboard's replacement edits apart from output the terminal sends by itself.
- The iOS `coalescesInteractiveOutput` option keeps remote echo on the normal display timer while typing, so separate output chunks can be drawn together. It defaults to `false`.
- `inverseDefaultBackgroundColor` gives reverse video (SGR 7) an opaque default background while default-background cells are drawn clear over the view's layer. Reversed default text is then drawn in that color on the default foreground color, not as an inverted color on a clear cell. It defaults to `nil`, which keeps SwiftTerm's own inversion.
- The Rust checkpoint import (`CheckpointBridge.swift`, `CheckpointGraphics.swift`) builds on iOS and visionOS as well as macOS. It encodes raw image pixels as PNG through ImageIO (`CGImageDestination`), which all three have, in place of the AppKit encoder.

Checkpoint preparation validates fallible state before replacing the destination. It preserves the receiving terminal's delegates and registered callbacks. Wire limits, parser-state tests, image tests, and same-suffix equivalence tests live in `Tests/MyTermPlatformTests/TerminalCheckpointTests.swift` in the parent repository.

When updating upstream, audit every added emulator field and bump the checkpoint version when required. Build both the macOS and iOS branches and repeat checkpoint continuation tests before changing this dependency.
