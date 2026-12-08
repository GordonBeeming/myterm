import XCTest
@testable import MyTermCore

final class AutomaticRemoteControlTests: XCTestCase {
    func testOnlyTypingWithTheSettingOnTakesControl() {
        XCTAssertTrue(AutomaticRemoteControl.keyTakesControl(settingEnabled: true, anotherDeviceControls: true,
                                                             commandHeld: false))
        XCTAssertFalse(AutomaticRemoteControl.keyTakesControl(settingEnabled: false, anotherDeviceControls: true,
                                                              commandHeld: false), "Off keeps #139's explicit Take control")
        XCTAssertFalse(AutomaticRemoteControl.keyTakesControl(settingEnabled: true, anotherDeviceControls: false,
                                                              commandHeld: false))
        XCTAssertFalse(AutomaticRemoteControl.keyTakesControl(settingEnabled: true, anotherDeviceControls: true,
                                                              commandHeld: true), "A command shortcut is not typing")
    }

    func testFirstKeyRequestsControlAndLaterKeysWaitBehindIt() {
        var input = HeldInput<String>()
        XCTAssertEqual(input.hold("l"), .requestControl)
        XCTAssertEqual(input.hold("s"), .held)
        XCTAssertEqual(input.elements, ["l", "s"])
    }

    func testAcceptedTakeoverReleasesTheHeldInputOnceInOrder() {
        var input = HeldInput<String>()
        _ = input.hold("l")
        _ = input.hold("s")
        XCTAssertEqual(input.release(), ["l", "s"])
        XCTAssertEqual(input.release(), [], "Nothing is sent twice")
        XCTAssertFalse(input.isHolding)
    }

    func testRejectedTakeoverDropsTheHeldInput() {
        var input = HeldInput<String>()
        _ = input.hold("l")
        input.drop()
        XCTAssertFalse(input.isHolding)
        XCTAssertEqual(input.release(), [])
        XCTAssertEqual(input.hold("x"), .requestControl, "The next key starts a new, explicit attempt")
    }

    func testTimeoutDropsOnlyItsOwnAttempt() {
        var input = HeldInput<String>()
        _ = input.hold("a")
        let first = input.attempt
        input.drop()
        _ = input.hold("b")
        input.drop(attempt: first)
        XCTAssertEqual(input.elements, ["b"], "A late timeout from the first attempt leaves the second alone")
        input.drop(attempt: input.attempt)
        XCTAssertFalse(input.isHolding)
    }

    func testInputOverCapacityIsDropped() {
        var input = HeldInput<Int>(capacity: 2)
        XCTAssertEqual(input.hold(1), .requestControl)
        XCTAssertEqual(input.hold(2), .held)
        XCTAssertEqual(input.hold(3), .dropped)
        XCTAssertEqual(input.release(), [1, 2])
    }

    func testAFullInputGivesUpARepeatToKeepARelease() {
        var input = HeldInput<String>(capacity: 3)
        _ = input.hold("press")
        _ = input.hold("repeat")
        _ = input.hold("repeat")
        XCTAssertTrue(input.hold("release", replacingLastWhere: { $0 == "repeat" }))
        XCTAssertEqual(input.release(), ["press", "repeat", "release"])
    }

    func testAFullInputWithNothingToGiveUpDoesNotHold() {
        var input = HeldInput<String>(capacity: 1)
        _ = input.hold("press")
        XCTAssertFalse(input.hold("release", replacingLastWhere: { $0 == "repeat" }))
        input.removeAll(where: { $0 == "press" })
        XCTAssertFalse(input.isHolding, "The press goes too, so a grant never sends it alone")
    }

    func testNothingHeldStartsNoRequestThroughAReplacement() {
        var input = HeldInput<String>()
        XCTAssertFalse(input.hold("release", replacingLastWhere: { _ in true }))
        XCTAssertFalse(input.isHolding)
    }
}
