@testable import MyTerm
import AppKit
import MyTermCore
import SwiftUI
import XCTest

/// Sends real key events through the application to a window hosting the palette, so a Tab
/// that never reaches the palette's field, whatever the model does with it, shows up here.
@MainActor
final class JumpPaletteTabKeyOfflineTests: XCTestCase {
    func testTabShiftTabAndDownReachThePalette() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "myterm-jump-tab-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let model = try AppModel(channel: .development, applicationSupportDirectory: directory,
                                 terminalEngine: nil, startsTerminalProcesses: false)
        model.toggleJumpPalette()
        let sections: [JumpPaletteSection] = [.workspaces, .workspaces, .terminals, .terminals]
        model.jumpPalette.rows = sections.enumerated().map { index, section in
            JumpPaletteRow(id: "row-\(index)", section: section, destination: .workspace(WorkspaceID()),
                           title: "Row \(index)", subtitle: "")
        }
        model.jumpPalette.selectedIndex = 0

        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 700),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: JumpPaletteView(model: model))
        // The test host owns the window's lifetime; AppKit releasing it on close would crash it.
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        addTeardownBlock { window.close() }
        // The field takes focus some run-loop turns after it appears, later on a busy machine.
        func fieldHasFocus() -> Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
        let deadline = Date().addingTimeInterval(10)
        while !fieldHasFocus(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertTrue(fieldHasFocus(), "the palette's field should hold focus before keys are sent")

        func press(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            NSApplication.shared.sendEvent(event)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }

        try press("\u{F701}", code: 125, flags: [.function, .numericPad])
        XCTAssertEqual(model.jumpPalette.selectedIndex, 1, "Down steps one row")
        try press("\t", code: 48)
        XCTAssertEqual(model.jumpPalette.selectedIndex, 2, "Tab jumps to the first row of the next group")
        try press("\u{19}", code: 48, flags: .shift)
        XCTAssertEqual(model.jumpPalette.selectedIndex, 0, "Shift-Tab jumps back to the previous group")
    }
}
