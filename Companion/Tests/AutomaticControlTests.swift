import Foundation
import MyTermCore
import MyTermRemote
import SwiftTerm
import UIKit
import XCTest
@testable import MyTermCompanion

/// Take control automatically (#277). Keys typed on a view-only terminal ask for control and wait
/// for the answer. They are sent once if the server accepts, and dropped on a rejection, a stale
/// revision or a timeout, following the takeover rules of #139.
@MainActor
final class AutomaticControlTests: XCTestCase {
    private let ownClient = UUID()
    private let otherClient = UUID()

    private func route() -> TerminalRoute {
        TerminalRoute(connectionID: testConnection(),
                      workspaceID: UUID(), groupID: UUID(), tabID: UUID(), sessionID: UUID(), title: "Shell")
    }

    /// A restored terminal that another device controls at `revision`.
    private func viewer(revision: UInt64 = 4) -> TerminalSurfaceState {
        let state = TerminalSurfaceState(route: route())
        state.presentNativeCheckpoint(Data("$ ".utf8), sequence: 1, generation: UUID())
        state.applyNativeControl(controller(otherClient, revision: revision), ownClient: ownClient)
        state.finishNativeCheckpoint(ownClient: ownClient)
        XCTAssertFalse(state.ownsControl)
        XCTAssertFalse(state.isAwaitingCheckpoint)
        return state
    }

    private func controller(_ owner: UUID?, revision: UInt64) -> NativeTerminalWire.Controller {
        NativeTerminalWire.Controller(owner: owner, revision: revision, ownerConnected: owner != nil)
    }

    private func bytes(_ text: String) -> Data { Data(text.utf8) }

    // MARK: Control across a lost connection

    /// Held control at revision 5, then lost the connection.
    private func interrupted() -> TerminalSurfaceState {
        let state = viewer()
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertTrue(state.ownsControl)
        state.nativeConnectionInterrupted()
        state.nativeConnectionInterrupted()
        XCTAssertEqual(state.receiveTypedInput(bytes("typed during the pause")), .dropped,
                       "Nothing typed while disconnected is kept to be sent later")
        return state
    }

    private func reattach(_ state: TerminalSurfaceState, to controller: NativeTerminalWire.Controller) {
        state.presentNativeCheckpoint(Data("$ ".utf8), sequence: 2, generation: UUID())
        state.applyNativeControl(controller, ownClient: ownClient)
        state.finishNativeCheckpoint(ownClient: ownClient)
    }

    func testControlComesBackWithTheConnection() {
        let state = interrupted()
        reattach(state, to: controller(ownClient, revision: 5))
        XCTAssertTrue(state.ownsControl)
        XCTAssertFalse(state.needsControlBack)
        XCTAssertNil(state.releaseAcceptedInput())
    }

    func testControlSomeoneElseTookMeanwhileStaysTheirs() {
        for owner in [otherClient, nil] {
            let state = interrupted()
            reattach(state, to: controller(owner, revision: 7))
            XCTAssertFalse(state.ownsControl)
            XCTAssertFalse(state.needsControlBack)
        }
    }

    func testAServerThatForgotTheLeaseIsAskedAgain() {
        let state = interrupted()
        reattach(state, to: controller(nil, revision: 0))
        XCTAssertFalse(state.ownsControl, "Nothing is sent until the server grants it")
        XCTAssertTrue(state.needsControlBack)
    }

    func testReleasedControlDoesNotComeBack() {
        let state = viewer()
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        state.beginNativeControlRequest(take: false)
        state.nativeConnectionInterrupted()
        reattach(state, to: controller(ownClient, revision: 5))
        XCTAssertFalse(state.ownsControl)
    }

    // MARK: Setting off

    func testWithTheSettingOffTypingOnAViewOnlyTerminalDoesNotTakeControl() async {
        let scene = SceneModel()
        let state = viewer()
        scene.terminalStates[state.route.id] = state
        await scene.sendTypedInput(bytes("l"), route: state.route, takesControlAutomatically: false)
        XCTAssertFalse(state.isControlRequestPending, "No control request is sent")
        XCTAssertFalse(state.heldInput.isHolding, "Nothing is held")
        XCTAssertFalse(state.ownsControl)
    }

    // MARK: Setting on

    func testFirstKeyAsksForControlAndLaterKeysWait() {
        let state = viewer()
        XCTAssertEqual(state.receiveTypedInput(bytes("l")), .requestControl(attempt: state.heldInput.attempt))
        XCTAssertEqual(state.receiveTypedInput(bytes("s")), .held)
        XCTAssertNil(state.releaseAcceptedInput(), "Nothing is sent before the server accepts")
    }

    func testAcceptedTakeoverSendsTheHeldKeysOnce() {
        let state = viewer(revision: 4)
        _ = state.receiveTypedInput(bytes("l"))
        _ = state.receiveTypedInput(bytes("s"))
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.releaseAcceptedInput(), bytes("ls"))
        XCTAssertNil(state.releaseAcceptedInput(), "The held keys are sent only once")
        XCTAssertEqual(state.receiveTypedInput(bytes("\r")), .send(bytes("\r")), "Later keys go straight through")
    }

    func testKeyTypedAfterAcceptanceIsSentBehindTheHeldKeys() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertEqual(state.receiveTypedInput(bytes("s")), .send(bytes("ls")))
        XCTAssertNil(state.releaseAcceptedInput())
    }

    func testRejectedTakeoverDropsTheHeldKeys() {
        let state = viewer(revision: 4)
        _ = state.receiveTypedInput(bytes("rm -rf build"))
        state.applyNativeControl(controller(otherClient, revision: 4), ownClient: ownClient, rejected: true)
        XCTAssertFalse(state.heldInput.isHolding)
        XCTAssertFalse(state.ownsControl, "The device stays a viewer")
        XCTAssertEqual(state.controllerConnectionID, otherClient, "and shows the actual controller")
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertNil(state.releaseAcceptedInput(), "A key from a rejected attempt is never sent")
    }

    func testStaleRevisionDropsTheHeldKeys() {
        // Another device took control in between, so the Mac rejects the takeover at the old
        // revision and reports the current controller.
        let state = viewer(revision: 4)
        _ = state.receiveTypedInput(bytes("q"))
        let third = UUID()
        state.applyNativeControl(controller(third, revision: 6), ownClient: ownClient, rejected: true)
        XCTAssertFalse(state.heldInput.isHolding)
        XCTAssertEqual(state.controllerConnectionID, third)
        XCTAssertEqual(state.receiveTypedInput(bytes("q")), .requestControl(attempt: state.heldInput.attempt),
                       "The next key is a new attempt at the revision now shown")
    }

    func testFailedRequestDropsTheHeldKeys() {
        // A stale observation is refused before it is sent, and a lease request can be denied.
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.beginUserControlRequest()
        state.controlRequestFailed()
        XCTAssertFalse(state.heldInput.isHolding)
        XCTAssertFalse(state.isControlRequestPending)
    }

    func testTimeoutDropsOnlyItsOwnAttempt() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("a"))
        let first = state.heldInput.attempt
        state.controlRequestFailed()
        _ = state.receiveTypedInput(bytes("b"))
        state.dropHeldInput(attempt: first)
        XCTAssertTrue(state.heldInput.isHolding, "The late timeout of the first attempt leaves the second")
        state.dropHeldInput(attempt: state.heldInput.attempt)
        XCTAssertFalse(state.heldInput.isHolding)
    }

    func testResyncDropsTheHeldKeys() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.prepareForReattachment()
        XCTAssertFalse(state.heldInput.isHolding)
    }

    func testKeysWhileRestoringAreDropped() {
        let state = TerminalSurfaceState(route: route())
        XCTAssertTrue(state.isAwaitingCheckpoint)
        XCTAssertEqual(state.receiveTypedInput(bytes("l")), .dropped)
        XCTAssertFalse(state.heldInput.isHolding)
    }

    func testControllerSendsStraightAway() {
        let state = viewer()
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertEqual(state.receiveTypedInput(bytes("l")), .send(bytes("l")))
    }

    func testRequestThatCannotBeSentDropsTheKeyAndKeepsTheViewer() async {
        // No connection, so the takeover fails at once.
        let scene = SceneModel()
        let state = viewer()
        scene.terminalStates[state.route.id] = state
        await scene.sendTypedInput(bytes("l"), route: state.route, takesControlAutomatically: true)
        XCTAssertFalse(state.heldInput.isHolding)
        XCTAssertFalse(state.isControlRequestPending)
        XCTAssertFalse(state.ownsControl)
        XCTAssertNotNil(scene.errorMessage)
    }

    // MARK: Opening a terminal

    func testWithTheSettingOffOpeningATerminalDoesNotAskForControl() async {
        let scene = SceneModel()
        let state = viewer()
        scene.terminalStates[state.route.id] = state
        await scene.takeControlOnView(state.route, takesControlAutomatically: false)
        XCTAssertNil(scene.errorMessage, "No control request is sent")
        XCTAssertFalse(state.ownsControl)
    }

    func testOpeningAViewOnlyTerminalAsksForControl() async {
        // No connection, so the request fails at once, which shows that it was sent.
        let scene = SceneModel()
        let state = viewer()
        scene.terminalStates[state.route.id] = state
        XCTAssertTrue(state.takesControlOnView)
        await scene.takeControlOnView(state.route, takesControlAutomatically: true)
        XCTAssertNotNil(scene.errorMessage)
        XCTAssertFalse(state.isControlRequestPending)
    }

    func testOpeningDoesNotAskWhileRestoringPendingOrInControl() {
        XCTAssertFalse(TerminalSurfaceState(route: route()).takesControlOnView, "Restoring")
        let pending = viewer()
        pending.beginUserControlRequest()
        XCTAssertFalse(pending.takesControlOnView, "A request is already on its way")
        let owner = viewer()
        owner.beginNativeControlRequest(take: true)
        owner.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertFalse(owner.takesControlOnView, "This device already has control")
    }

    func testAfterTheOtherDeviceTypesBackTypingHereTakesControlAgain() {
        let state = viewer(revision: 4)
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        state.applyNativeControl(controller(otherClient, revision: 6), ownClient: ownClient)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.receiveTypedInput(bytes("l")), .requestControl(attempt: state.heldInput.attempt))
    }

    // MARK: Review fixes

    func testUnansweredRequestStopsWaitingAndDropsItsKeys() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.beginUserControlRequest()
        state.expireControlRequest(serial: state.controlRequestSerial)
        XCTAssertFalse(state.isControlRequestPending, "The pane stops waiting, so Take over works again")
        XCTAssertFalse(state.heldInput.isHolding)
        XCTAssertTrue(state.takesControlOnView, "Opening or focusing the terminal can ask again")
    }

    func testExpiryOfAnEarlierRequestLeavesTheCurrentOneAlone() {
        let state = viewer()
        state.beginUserControlRequest()
        let earlier = state.controlRequestSerial
        _ = state.receiveTypedInput(bytes("l"))
        state.beginUserControlRequest()
        state.expireControlRequest(serial: earlier)
        XCTAssertTrue(state.isControlRequestPending)
        XCTAssertTrue(state.heldInput.isHolding)
    }

    func testKeysExpireEvenAfterAnUpdateClearedThePendingRequest() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.beginUserControlRequest()
        let serial = state.controlRequestSerial
        // A control update that does not answer the request, such as the other device's renewal.
        state.applyNativeControl(controller(otherClient, revision: 4), ownClient: ownClient)
        state.expireControlRequest(serial: serial)
        XCTAssertFalse(state.heldInput.isHolding, "A later grant cannot send keys from an expired request")
    }

    func testAnsweredRequestDoesNotExpire() {
        let state = viewer(revision: 4)
        _ = state.receiveTypedInput(bytes("l"))
        state.beginNativeControlRequest(take: true)
        let serial = state.controlRequestSerial
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        state.expireControlRequest(serial: serial)
        XCTAssertEqual(state.releaseAcceptedInput(), bytes("l"))
    }

    func testKeyReleaseOrRepeatGoesWithAHeldPressButNeverAsksForControl() {
        let state = viewer()
        XCTAssertEqual(state.receiveTypedInput(bytes("\u{1b}[97;1:3u"), asksForControl: false), .dropped,
                       "A release alone does not take control")
        XCTAssertFalse(state.heldInput.isHolding)
        _ = state.receiveTypedInput(bytes("a"))
        XCTAssertEqual(state.receiveTypedInput(bytes("a"), asksForControl: false), .held, "A repeat waits with its press")
        state.beginNativeControlRequest(take: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertEqual(state.releaseAcceptedInput(), bytes("aa"))
        XCTAssertEqual(state.receiveTypedInput(bytes("b"), asksForControl: false), .send(bytes("b")))
    }

    func testKeyBarTextCountsAsTyping() {
        let view = ClipboardTerminalView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let closable: TerminalView = view
        addTeardownBlock { await MainActor.run { closable.updateUiClosed() } }
        XCTAssertEqual(view.inputOrigin, .terminal)
        var origins: [ClipboardTerminalView.InputOrigin] = []
        let delegate = OriginRecorder { origins.append($0) }
        view.terminalDelegate = delegate
        view.typeFromAccessory("x")
        XCTAssertEqual(origins, [.typed])
    }

    // MARK: Second review

    func testADenialOfAnotherRequestKeepsTheTakeoverKeys() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        let takeover = UUID()
        state.beginUserControlRequest(requestID: takeover)
        // The Mac denies a renewal of a retired lease, which has its own request ID.
        state.controlRequestFailed(requestID: UUID())
        XCTAssertTrue(state.isControlRequestPending, "The takeover is still in flight")
        XCTAssertTrue(state.heldInput.isHolding, "Its keys still wait for the answer")
        state.controlRequestFailed(requestID: takeover)
        XCTAssertFalse(state.isControlRequestPending)
        XCTAssertFalse(state.heldInput.isHolding, "A denial of the takeover itself drops its keys")
    }

    func testAnExplicitRequestDropsKeysHeldForAnAutomaticOne() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
        state.beginNativeControlRequest(take: true)
        // An update that is not the answer clears the pending flag, and the person taps Take over.
        state.applyNativeControl(controller(otherClient, revision: 4), ownClient: ownClient)
        state.beginUserControlRequest(supersedesHeldInput: true)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertNil(state.releaseAcceptedInput(), "Keys from the automatic request are not sent after their deadline")
    }
}

@MainActor
private final class OriginRecorder: NSObject, @preconcurrency TerminalViewDelegate {
    let record: (ClipboardTerminalView.InputOrigin) -> Void
    init(_ record: @escaping (ClipboardTerminalView.InputOrigin) -> Void) { self.record = record }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        record((source as? ClipboardTerminalView)?.inputOrigin ?? .terminal)
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func bell(source: TerminalView) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
