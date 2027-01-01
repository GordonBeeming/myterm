import MyTermCore
import MyTermRemote
@testable import SwiftTerm
import SwiftUI
import UIKit
import XCTest
@testable import MyTermCompanion

/// What the terminal view tests build their views with.
@MainActor
extension XCTestCase {
    func makeView(height: CGFloat = 220) -> TerminalView {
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

    func fill(_ view: TerminalView, lines: Int = 100) {
        view.feed(text: (0..<lines).map { "line \($0)\r\n" }.joined())
    }

    func assertAtBottom(_ view: TerminalView, file: StaticString = #filePath, line: UInt = #line) {
        let bottom = max(0, view.contentSize.height - view.bounds.height + view.adjustedContentInset.bottom)
        XCTAssertEqual(view.contentOffset.y, bottom, accuracy: 1, file: file, line: line)
    }

    func viewportCoordinator(_ state: TerminalSurfaceState) -> RemoteTerminalView.Coordinator {
        let parent = RemoteTerminalView(state: state,
            onInput: { _ in }, onPasteImage: { _ in }, onResync: { _ in })
        let coordinator = parent.makeCoordinator()
        coordinator.checkpointRevision = 0
        coordinator.followOutputRevision = state.followOutputRevision
        return coordinator
    }

    func viewportState() -> TerminalSurfaceState {
        TerminalSurfaceState(route: testTerminalRoute())
    }
}
