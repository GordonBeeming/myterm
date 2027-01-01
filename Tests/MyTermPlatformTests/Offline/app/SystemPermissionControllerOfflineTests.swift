import MyTermCore
@testable import MyTermPlatform
import XCTest

@MainActor
final class SystemPermissionControllerOfflineTests: XCTestCase {
    func testRefreshThatReadBeforeARequestDoesNotOverwriteItsAnswer() async {
        let provider = FakePermissionProvider()
        provider.requestResults[.microphone] = .granted
        let controller = SystemPermissionController(provider: provider)
        await controller.refresh()

        provider.holdStatusRead(of: .microphone)
        let staleRefresh = Task { await controller.refresh() }
        while !provider.isHoldingStatusRead { await Task.yield() }

        await controller.request(.microphone)
        provider.releaseStatusRead(returning: .notDetermined)
        await staleRefresh.value

        XCTAssertEqual(controller.status(of: .microphone), .granted)
    }
}
