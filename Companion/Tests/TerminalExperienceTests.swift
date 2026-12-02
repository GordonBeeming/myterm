import MyTermCore
import MyTermRemote
@testable import SwiftTerm
import SwiftUI
import UIKit
import XCTest
@testable import MyTermCompanion

@MainActor
final class TerminalExperienceTests: XCTestCase {
    private func makeView(height: CGFloat = 220) -> TerminalView {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: height))
        view.automaticallyResizesTerminal = false
        view.acceptsUserInput = false
        view.sendsTerminalResponses = false
        view.usesIndependentViewport = true
        view.coalescesInteractiveOutput = true
        view.resize(cols: 100, rows: 40)
        view.layoutIfNeeded()
        addTeardownBlock { await MainActor.run { view.updateUiClosed() } }
        return view
    }

    private func fill(_ view: TerminalView, lines: Int = 100) {
        view.feed(text: (0..<lines).map { "line \($0)\r\n" }.joined())
    }

    private func assertAtBottom(_ view: TerminalView, file: StaticString = #filePath, line: UInt = #line) {
        let bottom = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        XCTAssertEqual(view.contentOffset.y, bottom, accuracy: 1, file: file, line: line)
    }

    func testViewOnlyPaneFollowsPhysicalBottomWithoutResizingHostGrid() {
        let view = makeView()
        fill(view)
        view.followOutput()
        assertAtBottom(view)
        fill(view, lines: 20)
        assertAtBottom(view)
        XCTAssertEqual(view.getTerminal().getDims().rows, 40)
        XCTAssertEqual(view.getTerminal().getDims().cols, 100)
        XCTAssertFalse(view.acceptsUserInput)
    }

    func testSpectatorHorizontalPanSurvivesScrollSynchronizationAndLiveOutput() async throws {
        let view = makeView()
        fill(view)
        view.followOutput()
        view.contentOffset.x = 180
        view.updateScroller()
        XCTAssertEqual(view.contentOffset.x, 180, accuracy: 1)
        fill(view, lines: 20)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(view.contentOffset.x, 180, accuracy: 1)
        XCTAssertTrue(view.followsOutput)
        assertAtBottom(view)
        view.followOutput()
        XCTAssertEqual(view.contentOffset.x, 180, accuracy: 1)
    }

    func testSpectatorHorizontalPositionRestoresWithFollowingAndFrozenCheckpoints() throws {
        for following in [true, false] {
            let original = makeView()
            fill(original)
            if following { original.followOutput() }
            else { original.scroll(toPosition: 0.3) }
            original.contentOffset.x = 180
            let viewport = original.captureViewport()
            let checkpoint = try original.getTerminal().exportCheckpoint()
            let restored = makeView()
            try restored.getTerminal().importCheckpoint(checkpoint)
            restored.restoreViewport(viewport)
            try restored.invalidateAfterCheckpointImport()
            XCTAssertEqual(restored.contentOffset.x, 180, accuracy: 1)
            XCTAssertEqual(restored.followsOutput, following)
        }
    }

    func testSpectatorHorizontalPanClampsWhenHostGridOrViewportChanges() {
        let view = makeView()
        fill(view)
        view.contentOffset.x = 180
        let cellWidth = view.contentSize.width / CGFloat(view.getTerminal().getDims().cols)
        let narrowerColumns = Int((view.bounds.width + 90) / cellWidth)
        view.resize(cols: narrowerColumns, rows: 40)
        view.updateScroller()
        let maximum = max(0, view.contentSize.width - view.bounds.width)
        XCTAssertGreaterThan(maximum, 0)
        XCTAssertLessThan(maximum, 180)
        XCTAssertEqual(view.contentOffset.x, maximum, accuracy: 1)
        view.frame.size.width = 2000
        view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.x, 0, accuracy: 1)
        XCTAssertEqual(view.getTerminal().getDims().cols, narrowerColumns)
    }

    func testShortPromptIsVisibleInsteadOfFollowingUnusedHostRows() async throws {
        let view = makeView()
        view.feed(text: "$ ")
        view.followOutput()
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 1)
        fill(view)
        view.feed(text: "\u{1b}[2J\u{1b}[H$ ")
        try await Task.sleep(for: .milliseconds(60))
        let buffer = view.getTerminal().displayBuffer
        let cellHeight = view.contentSize.height / CGFloat(buffer.lines.count)
        let cursorY = CGFloat(buffer.yBase + buffer.y) * cellHeight
        XCTAssertLessThanOrEqual(view.contentOffset.y, cursorY)
        XCTAssertGreaterThan(view.contentOffset.y + view.bounds.height, cursorY)
        XCTAssertTrue(view.followsOutput)
    }

    func testRestoringFrozenHostCheckpointKeepsViewerFollowing() throws {
        let host = makeView()
        fill(host)
        host.scroll(toPosition: 0.2)
        let frozen = try host.getTerminal().exportCheckpoint()
        let viewer = makeView()
        let local = viewer.captureViewport()
        try viewer.getTerminal().importCheckpoint(frozen)
        viewer.restoreViewport(local)
        try viewer.invalidateAfterCheckpointImport()
        XCTAssertTrue(viewer.followsOutput)
        assertAtBottom(viewer)
        fill(viewer, lines: 10)
        assertAtBottom(viewer)
    }

    func testViewOnlyMouseModeDoesNotStealHistoryPanning() throws {
        let view = makeView()
        view.feed(text: "\u{1b}[?1000h")
        XCTAssertNil(view.panMouseGesture)
        XCTAssertTrue(view.panGestureRecognizer.isEnabled)
        view.acceptsUserInput = true
        XCTAssertNotNil(view.panMouseGesture)
        view.acceptsUserInput = false
        XCTAssertNil(view.panMouseGesture)
        let checkpoint = try view.getTerminal().exportCheckpoint()
        let spectator = makeView()
        try spectator.getTerminal().importCheckpoint(checkpoint)
        try spectator.invalidateAfterCheckpointImport()
        XCTAssertNil(spectator.panMouseGesture)
        XCTAssertTrue(spectator.panGestureRecognizer.isEnabled)
    }

    func testAccessibilityPagingPausesFollowingAndResumesAtLiveOutput() {
        let view = makeView()
        view.contentInset.bottom = 20
        fill(view)
        view.followOutput()
        var captured: TerminalViewportState?
        view.onViewportChanged = { [weak view] in captured = view?.captureViewport() }
        XCTAssertTrue(view.accessibilityScroll(.up))
        XCTAssertFalse(view.followsOutput)
        XCTAssertEqual(captured?.followsOutput, false)
        let offset = view.contentOffset.y
        fill(view, lines: 20)
        XCTAssertEqual(view.contentOffset.y, offset, accuracy: 1)
        for _ in 0..<50 where !view.followsOutput {
            XCTAssertTrue(view.accessibilityScroll(.down))
        }
        XCTAssertTrue(view.followsOutput)
        assertAtBottom(view)
        fill(view, lines: 5)
        assertAtBottom(view)
    }

    func testAccessibilityPagingStopsAtSparsePromptInsteadOfBlankHostRows() {
        let view = makeView()
        fill(view)
        view.feed(text: "\u{1b}[2J\u{1b}[H$ ")
        view.followOutput()
        let liveOffset = view.contentOffset.y
        XCTAssertLessThan(liveOffset, view.contentSize.height - view.bounds.height)
        XCTAssertTrue(view.accessibilityScroll(.up))
        XCTAssertFalse(view.followsOutput)
        for _ in 0..<50 where !view.followsOutput {
            XCTAssertTrue(view.accessibilityScroll(.down))
        }
        XCTAssertTrue(view.followsOutput)
        XCTAssertEqual(view.contentOffset.y, liveOffset, accuracy: 1)
    }

    func testHistoryPositionSurvivesOutputAndCheckpointRestoreUntilJumpToLive() throws {
        let view = makeView()
        fill(view)
        view.scroll(toPosition: 0.3)
        let offset = view.contentOffset.y
        XCTAssertFalse(view.followsOutput)
        fill(view, lines: 10)
        XCTAssertEqual(view.contentOffset.y, offset, accuracy: 1)
        let local = view.captureViewport()
        let host = makeView()
        fill(host, lines: 110)
        try view.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        view.restoreViewport(local)
        try view.invalidateAfterCheckpointImport()
        XCTAssertFalse(view.followsOutput)
        XCTAssertEqual(view.contentOffset.y, offset, accuracy: 1)
        view.followOutput()
        XCTAssertTrue(view.followsOutput)
        assertAtBottom(view)
    }

    func testKeyboardAndRotationKeepFollowAtBottomAndHistoryStationary() {
        let view = makeView()
        fill(view)
        view.followOutput()
        view.frame.size.height = 130
        view.layoutIfNeeded()
        assertAtBottom(view)
        view.contentInset.bottom = 30
        view.layoutIfNeeded()
        assertAtBottom(view)
        view.scroll(toPosition: 0.2)
        let offset = view.contentOffset.y
        view.frame.size = CGSize(width: 500, height: 160)
        view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.y, offset, accuracy: 1)
        XCTAssertFalse(view.followsOutput)
    }

    /// Taking focus in a pane brings up the keyboard and the terminal keys, which changes the
    /// view's height. The Mac answers that with a new grid, and the companion applies it as a
    /// `resize` rather than a frame change. A frame change is already known to keep a following
    /// view pinned; this is the path that was never covered.
    func testAuthoritativeGridResizeKeepsAFollowingViewAtTheBottom() {
        let view = makeView()
        fill(view)
        view.followOutput()
        assertAtBottom(view)
        view.resize(cols: 100, rows: 30)
        view.layoutIfNeeded()
        XCTAssertTrue(view.followsOutput,
                      "A grid resize is not the viewer deciding to read history")
        assertAtBottom(view)
    }

    /// A tap on the status bar asks UIKit to rewind the active scroll view, and a terminal is one.
    /// The gesture is refused at the view rather than corrected afterwards, because by the time
    /// the offset has moved there is nothing left to say whether the viewer meant it.
    func testTheTerminalRefusesTheStatusBarScrollToTopGesture() {
        let view = ClipboardTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 220))
        XCTAssertFalse(view.scrollsToTop,
                       "Live terminal output has no top worth returning to")
        view.updateUiClosed()
    }

    func testViewOnlyFontChangeKeepsTheAuthoritativeGridAndAllowsHorizontalScrolling() {
        let view = makeView()
        view.automaticallyResizesTerminal = false
        view.applyTerminalGeometry(columns: 80, rows: 24)
        view.font = .monospacedSystemFont(ofSize: 22, weight: .regular)
        view.layoutIfNeeded()

        let dimensions = view.getTerminal().getDims()
        XCTAssertEqual(dimensions.cols, 80)
        XCTAssertEqual(dimensions.rows, 24)
        XCTAssertGreaterThan(view.contentSize.width, view.bounds.width)
        view.setContentOffset(CGPoint(x: 100, y: view.contentOffset.y), animated: false)
        view.followOutput()
        XCTAssertEqual(view.captureViewport().horizontalOffset, 100, accuracy: 1)
    }

    /// The gesture only reaches a scroll view that offers itself for it, so refusing it is what
    /// keeps a following pane at the bottom. This pins the behaviour the refusal protects.
    func testAScrollToTopOnAFollowingPaneWouldHaveLostTheBottom() {
        let view = makeView()
        fill(view)
        view.followOutput()
        assertAtBottom(view)
        view.setContentOffset(.zero, animated: false)
        view.layoutIfNeeded()
        XCTAssertEqual(view.contentOffset.y, 0, accuracy: 1,
                       "This is what the status bar tap did, and why it had to be refused")
    }

    /// `updateUIView` calls this when a view-only pane gains control, which is also when the
    /// keyboard arrives and the height changes.
    func testResizeToFitKeepsAFollowingViewAtTheBottom() {
        let view = makeView()
        fill(view)
        view.followOutput()
        assertAtBottom(view)
        view.acceptsUserInput = true
        view.automaticallyResizesTerminal = true
        view.resizeToFit()
        view.layoutIfNeeded()
        XCTAssertTrue(view.followsOutput)
        assertAtBottom(view)
    }

    /// A checkpoint arriving while the pane is at the bottom must come back at the bottom. The
    /// captured viewport is the one the companion hands to `restoreViewport`, and a viewport
    /// captured mid-transition is the suspect for a pane that lands on row zero.
    func testCheckpointImportWhileFollowingComesBackAtTheBottom() throws {
        let view = makeView()
        fill(view)
        view.followOutput()
        let captured = view.captureViewport()
        XCTAssertTrue(captured.followsOutput)
        let host = makeView()
        fill(host, lines: 100)
        try view.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        view.restoreViewport(captured)
        try view.invalidateAfterCheckpointImport()
        XCTAssertTrue(view.followsOutput)
        assertAtBottom(view)
    }

    /// The same import, but captured while the view has been squeezed to nothing the way it is
    /// during a focus change that brings up the keyboard and the terminal keys.
    func testCheckpointImportCapturedDuringALayoutTransitionStillComesBackAtTheBottom() throws {
        let view = makeView()
        fill(view)
        view.followOutput()
        view.frame.size.height = 0
        view.layoutIfNeeded()
        let captured = view.captureViewport()
        view.frame.size.height = 220
        view.layoutIfNeeded()
        let host = makeView()
        fill(host, lines: 100)
        try view.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        view.restoreViewport(captured)
        try view.invalidateAfterCheckpointImport()
        XCTAssertTrue(view.followsOutput, "A squeezed layout is not the viewer reading history")
        assertAtBottom(view)
    }

    func testCheckpointTrimKeepsRetainedTextAndClampsEvictedHistory() throws {
        let host = makeView()
        host.getTerminal().changeScrollback(80)
        fill(host, lines: 120)
        let viewer = makeView()
        try viewer.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        viewer.followOutput()
        viewer.scroll(toPosition: 0.7)
        let local = viewer.captureViewport()
        let buffer = viewer.getTerminal().displayBuffer
        let row = local.absoluteRow - buffer.linesTop
        let text = buffer.lines[row].translateToString(trimRight: true)
        fill(host, lines: 5)
        try viewer.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        viewer.restoreViewport(local)
        let restored = viewer.captureViewport()
        let updated = viewer.getTerminal().displayBuffer
        XCTAssertEqual(updated.lines[restored.absoluteRow - updated.linesTop].translateToString(trimRight: true), text)
        XCTAssertFalse(viewer.followsOutput)
        fill(host, lines: 200)
        try viewer.getTerminal().importCheckpoint(host.getTerminal().exportCheckpoint())
        viewer.restoreViewport(local)
        XCTAssertEqual(viewer.contentOffset.y, 0, accuracy: 1)
        XCTAssertFalse(viewer.followsOutput)
    }

    private func viewportCoordinator(_ state: TerminalSurfaceState) -> RemoteTerminalView.Coordinator {
        let parent = RemoteTerminalView(state: state,
            onInput: { _ in }, onPasteImage: { _ in }, onResize: { _, _ in }, onResync: { _ in })
        let coordinator = parent.makeCoordinator()
        coordinator.checkpointRevision = 0
        coordinator.followOutputRevision = state.followOutputRevision
        return coordinator
    }

    private func viewportState() -> TerminalSurfaceState {
        TerminalSurfaceState(route: TerminalRoute(
            connectionID: SavedConnectionID(relayOrigin: "https://relay.example.com", accountID: UUID(), hostID: UUID()),
            workspaceID: UUID(), groupID: UUID(), tabID: UUID(), sessionID: UUID(), title: "Terminal"))
    }

    func testNativeResizeRequestsFittedGeometryWithoutChangingTheEmulatorGrid() async throws {
        let view = makeView()
        let state = viewportState()
        state.usesNativeRelay = true
        var requested: [NativeTerminalResize] = []
        let coordinator = RemoteTerminalView(state: state, onInput: { _ in }, onPasteImage: { _ in },
            onResize: { _, _ in XCTFail("Unexpected legacy resize") },
            onNativeResize: { requested.append($0) }, onResync: { _ in }).makeCoordinator()

        coordinator.requestNativeResize(from: view)
        XCTAssertNil(coordinator.pendingResize)
        state.finishNativeCheckpoint(ownClient: UUID())
        state.ownsControl = true
        coordinator.requestNativeResize(from: view)
        view.frame.size.height += 40
        coordinator.requestNativeResize(from: view)
        await coordinator.pendingResize?.value

        let expected = try XCTUnwrap(NativeTerminalResize(fitting: view))
        XCTAssertEqual(requested, [expected])
        XCTAssertEqual(view.getTerminal().getDims().cols, 100)
        XCTAssertEqual(view.getTerminal().getDims().rows, 40)
    }

    func testImmediateDismantleSavesFrozenIntentAndCancelsDeferredUpdates() async {
        let state = viewportState()
        let coordinator = viewportCoordinator(state)
        let view = makeView()
        fill(view)
        view.scroll(toPosition: 0.3)
        coordinator.synchronizeViewport(from: view)
        XCTAssertTrue(state.isFollowingOutput, "The deferred publication has not run yet")
        RemoteTerminalView.dismantleUIView(view, coordinator: coordinator)
        XCTAssertFalse(state.isFollowingOutput)
        XCTAssertEqual(state.viewport?.followsOutput, false)
        state.resumeFollowingOutput()
        await Task.yield()
        XCTAssertTrue(state.isFollowingOutput, "An obsolete view must not overwrite the new viewer's intent")
    }

    func testDismantleHonoursJumpToLiveBeforeNextRepresentableUpdate() {
        let state = viewportState()
        let coordinator = viewportCoordinator(state)
        let view = makeView()
        fill(view)
        view.scroll(toPosition: 0.3)
        state.resumeFollowingOutput()
        RemoteTerminalView.dismantleUIView(view, coordinator: coordinator)
        XCTAssertTrue(state.isFollowingOutput)
        XCTAssertEqual(state.viewport?.followsOutput, true)
    }

    func testRemoteEchoBurstIsRenderedTogetherWhileTyping() async throws {
        let view = makeView()
        let observer = DisplayObserver()
        view.terminalDelegate = observer
        view.notifyUpdateChanges = true
        fill(view)
        view.followOutput()
        try await Task.sleep(for: .milliseconds(60))
        observer.draws = 0
        view.acceptsUserInput = true
        view.send(txt: "a")
        for _ in 0..<30 { view.feed(text: "a") }
        XCTAssertEqual(observer.draws, 0, "Receiving each echo chunk must not immediately redraw the terminal")
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertGreaterThan(observer.draws, 0)
        XCTAssertLessThan(observer.draws, 5, "A burst should coalesce into a frame rather than 30 redraws")
        XCTAssertTrue(String(decoding: view.getTerminal().getBufferAsData(), as: UTF8.self)
            .contains(String(repeating: "a", count: 30)), "Coalescing must preserve every received byte")
    }

    func testComposerMakesOneUnicodePasteWithOptionalReturnOutsideDelimiters() throws {
        let text = "Hello 👩🏽‍💻\r\nsecond line\rthird"
        XCTAssertEqual(try TerminalComposerDraft.pasteBytes(text, bracketed: true, appendReturn: false),
            Data("\u{1b}[200~Hello 👩🏽‍💻\nsecond line\nthird\u{1b}[201~".utf8))
        XCTAssertEqual(try TerminalComposerDraft.pasteBytes("echo hi", bracketed: true, appendReturn: true),
            Data("\u{1b}[200~echo hi\u{1b}[201~\r".utf8))
        XCTAssertEqual(try TerminalComposerDraft.pasteBytes("echo hi", bracketed: false, appendReturn: false),
            Data("echo hi".utf8))
    }

    func testComposerRejectsOversizedAndEmbeddedTerminalControls() {
        for text in ["", "text\u{1b}[201~", "text\u{0}", "text\u{9b}201~", "text\u{9d}52;",
                     String(repeating: "🙂", count: 20_000)] {
            XCTAssertThrowsError(try TerminalComposerDraft.pasteBytes(text, bracketed: true, appendReturn: true))
        }
    }

    func testComposerLayout() async throws {
        let scene = SceneModel()
        let connection = SavedConnectionID(relayOrigin: "https://relay.example.com", accountID: UUID(), hostID: UUID())
        let route = TerminalRoute(connectionID: connection, workspaceID: UUID(), groupID: UUID(), tabID: UUID(),
                                  sessionID: UUID(), title: "Build pipeline")
        let state = TerminalSurfaceState(route: route)
        let bytes = try makeView().getTerminal().exportCheckpoint()
        let checkpoint = try await CheckpointAssembler().ingest(
            metadata: MessageMetadata(hostID: route.hostID, runtimeID: UUID(), sessionID: route.sessionID),
            chunk: CheckpointChunkParameters(transferID: UUID(), generation: UUID(), sequence: 0,
                chunkIndex: 0, chunkCount: 1, totalBytes: bytes.count, bytes: bytes))
        state.apply(checkpoint: try XCTUnwrap(checkpoint))
        scene.terminalStates[route.id] = state
        let draft = scene.composerDraft(for: route)
        draft.text = "Explain the failing build, then suggest the smallest fix.\n\nKeep the public API unchanged."
        let controller = UIHostingController(rootView: TerminalComposerView(scene: scene, route: route, draft: draft))
        let originalWindow = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; originalWindow?.makeKey() }
        try await Task.sleep(for: .milliseconds(500))
        controller.view.layoutIfNeeded()
        let screenshot = UIGraphicsImageRenderer(bounds: controller.view.bounds).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: screenshot)
        attachment.name = "terminal-composer-view-only"
        attachment.lifetime = .keepAlways
        add(attachment)
        let path = FileManager.default.temporaryDirectory.appending(path: "terminal-composer-view-only.png")
        try XCTUnwrap(screenshot.pngData()).write(to: path)
        print("Composer snapshot: \(path.path)")
        XCTAssertEqual(draft.text, scene.composerDraft(for: route).text)
    }

    func testDraftsBelongToTerminalAndSurviveControlLossAndDismissal() async throws {
        let scene = SceneModel()
        let connection = SavedConnectionID(relayOrigin: "https://relay.example.com", accountID: UUID(), hostID: UUID())
        let route = TerminalRoute(connectionID: connection, workspaceID: UUID(), groupID: UUID(), tabID: UUID(),
                                  sessionID: UUID(), title: "One")
        let second = TerminalRoute(connectionID: connection, workspaceID: route.workspaceID, groupID: route.groupID,
                                   tabID: UUID(), sessionID: UUID(), title: "Two")
        let draft = scene.composerDraft(for: route)
        draft.text = "keep my draft"
        scene.sheet = .terminalComposer(route)
        scene.sheet = nil
        XCTAssertTrue(scene.composerDraft(for: route) === draft)
        XCTAssertEqual(scene.composerDraft(for: second).text, "")
        do {
            try await scene.insertComposedText(draft.text, appendReturn: true, route: route)
            XCTFail("A view-only or disconnected terminal must not accept a draft")
        } catch is TerminalComposerError {}
        XCTAssertEqual(draft.text, "keep my draft")
    }
}

private final class DisplayObserver: TerminalViewDelegate {
    var draws = 0
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { draws += 1 }
}
