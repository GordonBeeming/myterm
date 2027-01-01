import MyTermCore
import MyTermRemote
@testable import SwiftTerm
import SwiftUI
import UIKit
import XCTest
@testable import MyTermCompanion

@MainActor
final class TerminalExperienceOfflineTests: XCTestCase {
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

    func testComposerLayout() async throws {
        let scene = SceneModel()
        let connection = testConnection()
        let route = TerminalRoute(connectionID: connection, workspaceID: UUID(), groupID: UUID(), tabID: UUID(),
                                  sessionID: UUID(), title: "Build pipeline")
        let state = TerminalSurfaceState(route: route)
        let bytes = try makeView().getTerminal().exportCheckpoint()
        state.presentNativeCheckpoint(bytes, sequence: 0, generation: UUID())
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

    func testNativeResizeRequestsFittedGeometryWithoutChangingTheEmulatorGrid() async throws {
        let view = makeView()
        let state = viewportState()
        var requested: [NativeTerminalResize] = []
        let coordinator = RemoteTerminalView(state: state, onInput: { _ in }, onPasteImage: { _ in },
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
