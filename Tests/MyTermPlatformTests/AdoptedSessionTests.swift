#if DEBUG || MYTERM_RUST_WORKSPACES
import Foundation
import XCTest
@testable import MyTermPlatform

final class AdoptedSessionTests: XCTestCase {
    @MainActor
    func testAPaneAdoptsASessionOnceAndKeepsTheOneItHas() throws {
        let namespace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: namespace) }
        let backend = LocalRustWorkspaceBackend(namespace: namespace) { _ in throw CancellationError() }
        let pane = UUID(), session = UUID()

        try backend.adoptSession(paneID: pane, sessionID: session)
        try backend.adoptSession(paneID: pane, sessionID: UUID())

        XCTAssertEqual(try backend.selection(paneID: pane)?.sessionID, session)
    }
}
#endif
