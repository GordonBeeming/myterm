import Foundation
import MyTermCore
import XCTest

final class ServerPermissionAnswerTests: XCTestCase {
    func testOnlyThePermissionsShellsInheritAreRoutedThroughTheServer() {
        let routed = SystemPermission.allCases.filter(\.isServerRouted)
        XCTAssertEqual(Set(routed), [.accessibility, .screenRecording, .automation])
    }

    func testWireIdentifiersAreStableAndRoundTrip() {
        XCTAssertEqual(SystemPermission.accessibility.serverWireID, 1)
        XCTAssertEqual(SystemPermission.screenRecording.serverWireID, 2)
        XCTAssertEqual(SystemPermission.automation.serverWireID, 3)
        for permission in SystemPermission.allCases where permission.isServerRouted {
            XCTAssertEqual(permission.serverWireID.flatMap(SystemPermission.init(serverWireID:)), permission)
        }
        XCTAssertNil(SystemPermission(serverWireID: 0))
        XCTAssertNil(SystemPermission(serverWireID: 4))
    }

    func testRequestPayloadIsActionThenPermission() {
        XCTAssertEqual(ServerPermissionAnswer.requestPayload(for: .screenRecording, requesting: false), Data([0, 2]))
        XCTAssertEqual(ServerPermissionAnswer.requestPayload(for: .automation, requesting: true), Data([1, 3]))
        XCTAssertNil(ServerPermissionAnswer.requestPayload(for: .microphone, requesting: false))
    }

    func testStateBytesMapToPanelStatuses() {
        XCTAssertEqual(SystemPermissionStatus(serverWireState: 0), .unknown)
        XCTAssertEqual(SystemPermissionStatus(serverWireState: 1), .granted)
        XCTAssertEqual(SystemPermissionStatus(serverWireState: 2), .notGranted)
        XCTAssertEqual(SystemPermissionStatus(serverWireState: 3), .denied)
        XCTAssertEqual(SystemPermissionStatus(serverWireState: 4), .notDetermined)
        XCTAssertNil(SystemPermissionStatus(serverWireState: 5))
    }

    func testReplyForTheRequestedPermissionBecomesItsStatus() {
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([2, 1]), for: .screenRecording), .status(.granted))
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([1, 2]), for: .accessibility), .status(.notGranted))
    }

    func testMismatchedOrMalformedRepliesAreUnavailableNotAGrant() {
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([1, 1]), for: .screenRecording), .unavailable)
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([2]), for: .screenRecording), .unavailable)
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([2, 9]), for: .screenRecording), .unavailable)
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data([2, 1, 0]), for: .screenRecording), .unavailable)
    }

    func testAnOlderServerRejectingTheRequestNeedsARestart() {
        let rejection = Data("Start or attach to a terminal session first".utf8)
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data(), for: .automation, endedWith: rejection),
                       .serverPredatesReporting)
    }

    func testAnyOtherEndedMessageIsUnavailableRatherThanARestartPrompt() {
        let busy = Data("Local terminal descriptor budget reached".utf8)
        XCTAssertEqual(ServerPermissionAnswer.decode(replyPayload: Data(), for: .automation, endedWith: busy), .unavailable)
    }

    func testPanelStatusNeverFallsBackToAGrant() {
        XCTAssertEqual(ServerPermissionAnswer.status(.denied).panelStatus, .denied)
        XCTAssertEqual(ServerPermissionAnswer.serverPredatesReporting.panelStatus, .restartRequired)
        XCTAssertEqual(ServerPermissionAnswer.unavailable.panelStatus, .unknown)
    }

    func testRestartRequiredIsLabelledAndOffersNoRequest() {
        XCTAssertEqual(SystemPermissionStatus.restartRequired.label, "Unknown — restart required")
        for permission in [SystemPermission.accessibility, .screenRecording, .automation] {
            XCTAssertNil(permission.requestButtonTitle(for: .restartRequired))
        }
    }
}
