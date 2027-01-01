import SwiftUI
import UIKit
import XCTest
@testable import MyTermCompanion

final class BrowserFileTabOfflineTests: XCTestCase {
    /// A tab whose address is a file on its server is a page like any other, not a card that
    /// hands the file to the viewer.
    @MainActor
    func testATabShowingAServerFileIsABrowser() async throws {
        let account = AccountUITestFixture.account()
        account.serverOverride = { _ in RecordingServer() }
        let route = BrowserRoute(connectionID: ServerConnectionID(relayOrigin: "https://relay.example", accountID: UUID(),
                                                                  serverID: AccountUITestFixture.servers[0].id),
                                 workspaceID: UUID(), groupID: UUID(), tabID: UUID(), title: "Notes",
                                 url: URL(fileURLWithPath: "/srv/site/index.html"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: BrowserMetadataView(scene: SceneModel(account: account), route: route, embedded: true))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        func hasAddressField(_ view: UIView) -> Bool {
            if (view as? UITextField)?.placeholder == "Address" { return true }
            return view.subviews.contains(where: hasAddressField)
        }
        for _ in 0..<50 where !hasAddressField(window) { try await Task.sleep(for: .milliseconds(100)) }

        XCTAssertTrue(hasAddressField(window))
    }
}
