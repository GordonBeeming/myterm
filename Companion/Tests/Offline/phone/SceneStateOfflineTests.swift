import Foundation
import ImageIO
import UniformTypeIdentifiers
import MyTermCore
import MyTermRemote
import XCTest
import UIKit
@testable import MyTermCompanion

@MainActor
final class SceneStateOfflineTests: XCTestCase {
    func testVisiblePanesFromSeveralServersEachHoldATerminalUntilTheyLeave() async throws {
        let (scene, channels) = sceneWithTerminals()
        let routes = (0..<4).map { testTerminalRoute(connectionID: testConnection(serverID: "server-\($0 % 2)")) }
        let owner = UUID()
        scene.configureVisibleWorkspaceTerminals(routes, ownerID: owner)
        XCTAssertEqual(scene.liveTerminalIDs, Set(routes.map(\.id)))
        try await settle { channels().count == 4 }

        scene.configureVisibleWorkspaceTerminals(Array(routes.prefix(2)), ownerID: owner)
        XCTAssertEqual(scene.liveTerminalIDs, Set(routes.prefix(2).map(\.id)))
        try await settle { channels().filter(\.isClosed).count == 2 }
    }

    func testTheTerminalClosesWhenTheGracePeriodEndsAndReopensOnReturn() async throws {
        let (scene, recorder, route) = backgroundScene(graceEnds: true)
        await scene.sceneDidEnterBackground()
        try await settle { !scene.isInBackgroundGrace && recorder.ended == 1 }
        XCTAssertTrue(scene.liveTerminalIDs.isEmpty)
        await scene.sceneDidBecomeActive()
        XCTAssertEqual(scene.liveTerminalIDs, [route.id])
    }

    func testTheTerminalClosesWhenIOSTakesTheBackgroundTimeBack() async throws {
        let (scene, recorder, _) = backgroundScene(graceEnds: false)
        await scene.sceneDidEnterBackground()
        try XCTUnwrap(recorder.expire)()
        try await settle { recorder.ended == 1 }
        XCTAssertTrue(scene.liveTerminalIDs.isEmpty)
    }

    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
}
