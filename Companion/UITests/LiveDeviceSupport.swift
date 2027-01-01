import XCTest

extension XCUIApplication {
    @MainActor
    func createWorkspaceAndWaitForDetail() throws {
        let addMenu = buttons["Add folder or workspace"].firstMatch
        let isConnected = addMenu.wait(for: \.isHittable, toEqual: true, timeout: 20)
        _ = try XCTUnwrap(isConnected ? addMenu : nil, "The server must connect before creating a workspace.")
        let currentDetail = buttons["manage-workspace"].firstMatch
        let previousTitle = currentDetail.exists ? currentDetail.value as? String : nil
        addMenu.tap()
        buttons["Add workspace"].tap()
        let opened = buttons.matching(NSPredicate(
            format: "identifier == %@ AND value MATCHES %@ AND value != %@",
            "manage-workspace", "^Workspace [0-9]+$", previousTitle ?? ""
        )).firstMatch
        let didOpen = opened.wait(for: \.isHittable, toEqual: true, timeout: 10)
        _ = try XCTUnwrap(didOpen ? opened : nil, "Creation must open the new workspace detail.")
    }

}
