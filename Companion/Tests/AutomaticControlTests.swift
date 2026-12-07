import Foundation
import MyTermCore
import MyTermRemote
import XCTest
@testable import MyTermCompanion

/// Take control automatically (#277). Keys typed on a view-only terminal ask for control and wait
/// for the answer. They are sent once if the Mac accepts, and dropped on a rejection, a stale
/// revision or a timeout, following the takeover rules of #139.
@MainActor
final class AutomaticControlTests: XCTestCase {
    private let ownClient = UUID()
    private let otherClient = UUID()

    private func route() -> TerminalRoute {
        TerminalRoute(connectionID: SavedConnectionID(relayOrigin: "https://relay.example",
                                                      accountID: UUID(), hostID: UUID()),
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
        XCTAssertNil(state.releaseAcceptedInput(), "Nothing is sent before the Mac accepts")
    }

    func testAcceptedTakeoverSendsTheHeldKeysOnce() {
        let state = viewer(revision: 4)
        _ = state.receiveTypedInput(bytes("l"))
        _ = state.receiveTypedInput(bytes("s"))
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertTrue(state.ownsControl)
        XCTAssertEqual(state.releaseAcceptedInput(), bytes("ls"))
        XCTAssertNil(state.releaseAcceptedInput(), "The held keys are sent only once")
        XCTAssertEqual(state.receiveTypedInput(bytes("\r")), .send(bytes("\r")), "Later keys go straight through")
    }

    func testKeyTypedAfterAcceptanceIsSentBehindTheHeldKeys() {
        let state = viewer()
        _ = state.receiveTypedInput(bytes("l"))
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
        owner.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        XCTAssertFalse(owner.takesControlOnView, "This device already has control")
    }

    func testAfterTheOtherDeviceTypesBackTypingHereTakesControlAgain() {
        let state = viewer(revision: 4)
        state.applyNativeControl(controller(ownClient, revision: 5), ownClient: ownClient)
        state.applyNativeControl(controller(otherClient, revision: 6), ownClient: ownClient)
        XCTAssertFalse(state.ownsControl)
        XCTAssertEqual(state.receiveTypedInput(bytes("l")), .requestControl(attempt: state.heldInput.attempt))
    }
}
