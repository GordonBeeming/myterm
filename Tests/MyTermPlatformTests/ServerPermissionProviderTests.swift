#if os(macOS)
import MyTermCore
import XCTest
@testable import MyTermPlatform

@MainActor
final class ServerPermissionProviderTests: XCTestCase {
    func testServerRoutedRowsReportTheServersAnswerNotTheAppsGrant() async {
        let probe = FakeServerProbe(answers: [.accessibility: .status(.granted), .screenRecording: .status(.denied)])
        let provider = LiveSystemPermissionProvider(serverProbe: probe)

        let accessibility = await provider.currentStatus(of: .accessibility)
        let screenRecording = await provider.currentStatus(of: .screenRecording)

        XCTAssertEqual(accessibility, .granted)
        XCTAssertEqual(screenRecording, .denied)
        XCTAssertEqual(probe.calls.map(\.requesting), [false, false])
    }

    func testAnOlderServerShowsRestartRequired() async {
        let probe = FakeServerProbe(answers: [.automation: .serverPredatesReporting])
        let provider = LiveSystemPermissionProvider(serverProbe: probe)
        let status = await provider.currentStatus(of: .automation)
        XCTAssertEqual(status, .restartRequired)
    }

    func testAnUnreachableServerIsNotChecked() async {
        let probe = FakeServerProbe(answers: [:])
        let provider = LiveSystemPermissionProvider(serverProbe: probe)
        let status = await provider.currentStatus(of: .screenRecording)
        XCTAssertEqual(status, .unknown)
    }

    func testWithoutAServerTheAppsOwnGrantIsNeverShown() async {
        let provider = LiveSystemPermissionProvider(serverProbe: nil)
        let accessibility = await provider.currentStatus(of: .accessibility)
        let screenRecording = await provider.currentStatus(of: .screenRecording)
        let automation = await provider.currentStatus(of: .automation)
        XCTAssertEqual([accessibility, screenRecording, automation], [.unknown, .unknown, .unknown])
    }

    func testRequestingAsksTheServerToPromptAsItself() async {
        let probe = FakeServerProbe(answers: [.screenRecording: .status(.notDetermined)])
        let provider = LiveSystemPermissionProvider(serverProbe: probe)

        let result = await provider.request(.screenRecording)

        XCTAssertEqual(result, .notDetermined)
        XCTAssertEqual(probe.calls.map(\.requesting), [true])
        XCTAssertEqual(probe.calls.map(\.permission), [.screenRecording])
    }

    func testControllerKeepsTheServerAnswerAcrossARefresh() async {
        let probe = FakeServerProbe(answers: [.accessibility: .serverPredatesReporting])
        let controller = SystemPermissionController(provider: LiveSystemPermissionProvider(serverProbe: probe))
        await controller.refresh()
        XCTAssertEqual(controller.status(of: .accessibility), .restartRequired)
    }
}

private final class FakeServerProbe: ServerPermissionProbing, @unchecked Sendable {
    struct Call: Equatable { let permission: SystemPermission; let requesting: Bool }

    private let lock = NSLock()
    private let answers: [SystemPermission: ServerPermissionAnswer]
    private var recorded: [Call] = []

    init(answers: [SystemPermission: ServerPermissionAnswer]) { self.answers = answers }

    var calls: [Call] { lock.withLock { recorded } }

    func status(of permission: SystemPermission, requesting: Bool) async -> ServerPermissionAnswer {
        lock.withLock { recorded.append(Call(permission: permission, requesting: requesting)) }
        return answers[permission] ?? .unavailable
    }
}
#endif
