import MyTermRemote
@testable import SwiftTerm
import SwiftUI
import UIKit
import XCTest
@testable import MyTermCompanion

@MainActor
final class TerminalDisplayTests: XCTestCase {
    /// A monospaced font whose cell is 0.6 of its point size, close to SF Mono.
    private let linearCell: (CGFloat) -> CGFloat = { $0 * 0.6 }

    // MARK: Fit terminal to screen

    func testNarrowGridKeepsThePreferredSize() {
        let size = TerminalFontFit.fontSize(availableWidth: 800, columns: 80, preferred: 13, cellWidth: linearCell)
        XCTAssertEqual(size, 13)
    }

    func testWideGridShrinksUntilEveryColumnFits() {
        let size = TerminalFontFit.fontSize(availableWidth: 800, columns: 160, preferred: 13, cellWidth: linearCell)
        XCTAssertLessThan(size, 13)
        XCTAssertLessThanOrEqual(160 * linearCell(size), 800)
        XCTAssertGreaterThan(160 * linearCell(size + TerminalFontFit.step), 800,
                             "The largest size that fits is chosen")
    }

    func testGridTooWideForTheMinimumKeepsTheMinimumAndScrolls() {
        let size = TerminalFontFit.fontSize(availableWidth: 390, columns: 240, preferred: 13, cellWidth: linearCell)
        XCTAssertEqual(size, TerminalFontFit.minimumFontSize)
        XCTAssertGreaterThan(240 * linearCell(size), 390)
    }

    func testFittingNeverGrowsPastThePreferredSize() {
        let size = TerminalFontFit.fontSize(availableWidth: 2_000, columns: 20, preferred: 11, cellWidth: linearCell)
        XCTAssertEqual(size, 11)
    }

    func testPreferredSizeBelowTheMinimumIsKept() {
        let size = TerminalFontFit.fontSize(availableWidth: 100, columns: 200, preferred: 7, cellWidth: linearCell)
        XCTAssertEqual(size, 7)
    }

    func testRotationToLandscapeGivesLargerText() {
        let portrait = TerminalFontFit.fontSize(availableWidth: 820, columns: 140, preferred: 13, cellWidth: linearCell)
        let landscape = TerminalFontFit.fontSize(availableWidth: 1_180, columns: 140, preferred: 13, cellWidth: linearCell)
        XCTAssertLessThan(portrait, landscape)
        XCTAssertLessThanOrEqual(140 * linearCell(portrait), 820)
        XCTAssertLessThanOrEqual(140 * linearCell(landscape), 1_180)
    }

    func testZeroWidthOrEmptyGridKeepsThePreferredSize() {
        XCTAssertEqual(TerminalFontFit.fontSize(availableWidth: 0, columns: 80, preferred: 13, cellWidth: linearCell), 13)
        XCTAssertEqual(TerminalFontFit.fontSize(availableWidth: 400, columns: 0, preferred: 13, cellWidth: linearCell), 13)
    }

    func testSettingOffOrControllingKeepsThePreferredSize() {
        XCTAssertEqual(TerminalFontFit.effectiveFontSize(preferred: 13, fitsToScreen: false, hasControl: false,
                                                         availableWidth: 400, columns: 200, cellWidth: linearCell), 13)
        XCTAssertEqual(TerminalFontFit.effectiveFontSize(preferred: 13, fitsToScreen: true, hasControl: true,
                                                         availableWidth: 400, columns: 200, cellWidth: linearCell), 13)
        XCTAssertLessThan(TerminalFontFit.effectiveFontSize(preferred: 13, fitsToScreen: true, hasControl: false,
                                                            availableWidth: 400, columns: 60, cellWidth: linearCell), 13)
    }

    func testMeasuredCellsMatchTheTerminalView() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        addTeardownBlock { await MainActor.run { view.updateUiClosed() } }
        let scale = view.traitCollection.displayScale
        for size in stride(from: CGFloat(8), through: 16, by: 0.5) {
            view.font = .monospacedSystemFont(ofSize: size, weight: .regular)
            XCTAssertEqual(TerminalFontFit.measuredCellWidth(fontSize: size, displayScale: scale),
                           view.cellDimension.width, accuracy: 0.001, "size \(size)")
        }
    }

    func testViewOnlyPaneFitsTheControllersColumnsWhenTheSettingIsOn() {
        let (view, coordinator) = makePane(fitsToScreen: true)
        XCTAssertLessThan(coordinator.displayFontSize(for: view), 13)
        coordinator.refitFont(view)
        XCTAssertLessThanOrEqual(view.contentSize.width, view.bounds.width + 1,
                                 "Every column is visible without scrolling sideways")
        XCTAssertEqual(view.getTerminal().getDims().cols, 120, "The controller's grid is not changed")
    }

    func testViewOnlyPaneKeepsTodaysSizeWhenTheSettingIsOff() {
        let (view, coordinator) = makePane(fitsToScreen: false)
        XCTAssertEqual(coordinator.displayFontSize(for: view), 13)
        coordinator.refitFont(view)
        XCTAssertEqual(view.font.pointSize, 13)
    }

    func testControllingPaneKeepsThePreferredSize() {
        let (view, coordinator) = makePane(fitsToScreen: true)
        coordinator.parent.state.ownsControl = true
        XCTAssertEqual(coordinator.displayFontSize(for: view), 13)
    }

    // MARK: Match device light or dark mode

    func testAppearanceSettingOffKeepsTheTerminalsColors() {
        XCTAssertNil(TerminalAppearancePalette.palette(matchesDeviceAppearance: false, colorScheme: .light))
        XCTAssertNil(TerminalAppearancePalette.palette(matchesDeviceAppearance: false, colorScheme: .dark))
    }

    func testAppearanceFollowsTheColorScheme() {
        XCTAssertEqual(TerminalAppearancePalette.palette(matchesDeviceAppearance: true, colorScheme: .light), .light)
        XCTAssertEqual(TerminalAppearancePalette.palette(matchesDeviceAppearance: true, colorScheme: .dark), .dark)
    }

    func testScrollHintShowsOnlyWhenTheGridIsWiderThanTheVisiblePane() {
        XCTAssertEqual(TerminalScrollHint.showsHint(contentWidth: 1_400, boundsWidth: 1_072,
                                                    offsetX: 0, isInWindow: true), true)
        XCTAssertEqual(TerminalScrollHint.showsHint(contentWidth: 1_071, boundsWidth: 1_072,
                                                    offsetX: 0, isInWindow: true), false)
        XCTAssertEqual(TerminalScrollHint.showsHint(contentWidth: 1_400, boundsWidth: 1_072,
                                                    offsetX: 40, isInWindow: true), false)
    }

    /// A second view of the same pane with no width made the hint flicker on a fitted terminal.
    func testViewWithoutWidthOrWindowDoesNotDecideTheScrollHint() {
        XCTAssertNil(TerminalScrollHint.showsHint(contentWidth: 1_071, boundsWidth: 0,
                                                  offsetX: 0, isInWindow: true))
        XCTAssertNil(TerminalScrollHint.showsHint(contentWidth: 1_071, boundsWidth: 1_072,
                                                  offsetX: 0, isInWindow: false))
    }

    func testDarkPaletteIsTheTerminalsOwnDefault() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        addTeardownBlock { await MainActor.run { view.updateUiClosed() } }
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor,
                                                          TerminalAppearancePalette.dark.foreground))
        XCTAssertEqual(view.layer.backgroundColor.map { UIColor(cgColor: $0) }.map {
            TerminalAppearancePalette.sameColor($0, TerminalAppearancePalette.dark.background)
        }, true)
    }

    func testPaneWithTheSettingOffIsNotRecolored() {
        let (view, coordinator) = makePane(fitsToScreen: false)
        let foreground = view.nativeForegroundColor
        let background = view.layer.backgroundColor
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(view.nativeForegroundColor === foreground)
        XCTAssertEqual(view.layer.backgroundColor, background)
        XCTAssertNil(coordinator.appliedPalette)
    }

    func testLightModeRecolorsThePaneAndTurningItOffRestoresIt() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.light.foreground))
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.layer.backgroundColor.map { UIColor(cgColor: $0) }, .white))

        coordinator.parent = RemoteTerminalView(state: coordinator.parent.state, palette: nil,
                                                onInput: { _ in }, onPasteImage: { _ in },
                                                onResize: { _, _ in }, onResync: { _ in })
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.dark.foreground))
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.layer.backgroundColor.map { UIColor(cgColor: $0) }, .black))
        XCTAssertNil(coordinator.appliedPalette)
    }

    func testProgramColorsStayAcrossUpdatesAndAppearanceChanges() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]10;rgb:ff/00/00\u{07}", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(coordinator.programColors.programSetColors)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, .red))

        coordinator.parent = RemoteTerminalView(state: coordinator.parent.state, palette: .dark,
                                                onInput: { _ in }, onPasteImage: { _ in },
                                                onResize: { _, _ in }, onResync: { _ in })
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, .red),
                      "Changing the appearance keeps the program's color")
    }

    func testBlackProgramBackgroundStaysInLightMode() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]11;rgb:00/00/00\u{1b}\\", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(coordinator.programColors.programSetColors)
        XCTAssertGreaterThan(view.nativeBackgroundColor.cgColor.alpha, 0, "The program's black background is kept")
    }

    func testCheckpointColorsAreReplacedByThePalette() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]10;rgb:ff/00/00\u{07}", to: view, coordinator)
        // A checkpoint carries the Mac's theme colors.
        view.nativeForegroundColor = UIColor(red: 0.9, green: 0.9, blue: 0.8, alpha: 1)
        view.nativeBackgroundColor = UIColor(red: 0.1, green: 0.1, blue: 0.2, alpha: 1)
        coordinator.applyAppearance(to: view, importedCheckpoint: true)
        XCTAssertFalse(coordinator.programColors.programSetColors)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.light.foreground))
        XCTAssertEqual(view.nativeBackgroundColor.cgColor.alpha, 0)
    }

    func testTerminalResetAfterAProgramColorGetsThePaletteBack() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]10;rgb:ff/00/00\u{07}", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}c", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        XCTAssertFalse(coordinator.programColors.programSetColors)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.light.foreground))
    }

    func testCheckpointWithTheSettingOffIsRecoloredWhenItTurnsOn() {
        let (view, coordinator) = makePane(fitsToScreen: false)
        feed("\u{1b}]10;rgb:ff/00/00\u{07}", to: view, coordinator)
        // A checkpoint carries the Mac's theme colors.
        view.nativeForegroundColor = UIColor(red: 0.9, green: 0.9, blue: 0.8, alpha: 1)
        coordinator.applyAppearance(to: view, importedCheckpoint: true)
        XCTAssertFalse(coordinator.programColors.programSetColors, "The checkpoint replaced the program's color")

        coordinator.parent = RemoteTerminalView(state: coordinator.parent.state, palette: .light,
                                                onInput: { _ in }, onPasteImage: { _ in },
                                                onResize: { _, _ in }, onResync: { _ in })
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.light.foreground))
    }

    func testProgramBackgroundAfterAResetKeepsThePaletteForeground() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]10;rgb:ff/00/00\u{07}", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        // SwiftTerm's reset keeps the red text color, and the program then sets only a background.
        feed("\u{1b}c\u{1b}]11;rgb:00/00/00\u{07}", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        XCTAssertFalse(coordinator.programColors.programSetForeground)
        XCTAssertTrue(coordinator.programColors.programSetBackground)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, TerminalAppearancePalette.light.foreground))
        XCTAssertGreaterThan(view.nativeBackgroundColor.cgColor.alpha, 0, "The program's black background is kept")
    }

    func testReverseVideoUsesThePaletteBackgroundOnlyWhileTheSettingIsOn() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        XCTAssertNil(view.inverseDefaultBackgroundColor)
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.inverseDefaultBackgroundColor, .white))

        coordinator.parent = RemoteTerminalView(state: coordinator.parent.state, palette: nil,
                                                onInput: { _ in }, onPasteImage: { _ in },
                                                onResize: { _, _ in }, onResync: { _ in })
        coordinator.applyAppearance(to: view)
        XCTAssertNil(view.inverseDefaultBackgroundColor, "SwiftTerm's own inversion is back")
    }

    func testColorTrackerRecordsEachColorAndResetClearsBoth() {
        var tracker = ProgramColorTracker()
        tracker.scan(Array("\u{1b}]10;#ff0000\u{07}".utf8))
        XCTAssertTrue(tracker.programSetForeground)
        XCTAssertFalse(tracker.programSetBackground)
        tracker.scan(Array("\u{1b}c\u{1b}]11;#000000\u{07}".utf8))
        XCTAssertFalse(tracker.programSetForeground)
        XCTAssertTrue(tracker.programSetBackground)
    }

    func testOneOSC10WithTwoColorsKeepsBoth() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .light)
        coordinator.applyAppearance(to: view)
        feed("\u{1b}]10;#ff0000;#0000ff\u{07}", to: view, coordinator)
        coordinator.applyAppearance(to: view)
        XCTAssertTrue(TerminalAppearancePalette.sameColor(view.nativeForegroundColor, .red))
        XCTAssertGreaterThan(view.nativeBackgroundColor.cgColor.alpha, 0, "The program's blue background is kept")
    }

    func testTurningTheSettingOffFromTheDarkPaletteClearsReverseVideo() {
        let (view, coordinator) = makePane(fitsToScreen: false, palette: .dark)
        coordinator.applyAppearance(to: view)
        XCTAssertNotNil(view.inverseDefaultBackgroundColor)

        coordinator.parent = RemoteTerminalView(state: coordinator.parent.state, palette: nil,
                                                onInput: { _ in }, onPasteImage: { _ in },
                                                onResize: { _, _ in }, onResync: { _ in })
        coordinator.applyAppearance(to: view)
        XCTAssertNil(view.inverseDefaultBackgroundColor)
        XCTAssertNil(coordinator.appliedPalette)
    }

    func testColorTrackerReadsEachColorOfOneSequence() {
        var tracker = ProgramColorTracker()
        tracker.scan(Array("\u{1b}]10;?;#000000\u{07}".utf8))
        XCTAssertFalse(tracker.programSetForeground, "A query sets nothing")
        XCTAssertTrue(tracker.programSetBackground)

        tracker.reset()
        tracker.scan(Array("\u{1b}]11;#000000;#ff0000\u{1b}\\".utf8))
        XCTAssertFalse(tracker.programSetForeground, "The second color of OSC 11 is the cursor")
        XCTAssertTrue(tracker.programSetBackground)

        tracker.reset()
        tracker.scan(Array("\u{1b}]10;#ff0000;".utf8))
        tracker.scan(Array("#0000ff\u{07}".utf8))
        XCTAssertTrue(tracker.programSetForeground)
        XCTAssertTrue(tracker.programSetBackground, "A sequence split across chunks is read whole")
    }

    func testColorTrackerDropsAColorSequenceThatNeverEnds() {
        var tracker = ProgramColorTracker()
        tracker.scan(Array(("\u{1b}]10;" + String(repeating: "x", count: 600)).utf8))
        tracker.scan(Array("\u{07}\u{1b}]11;#000000\u{07}".utf8))
        XCTAssertFalse(tracker.programSetForeground)
        XCTAssertTrue(tracker.programSetBackground, "Later sequences are still read")
    }

    func testColorTrackerSeesSequencesSplitAcrossChunks() {
        var tracker = ProgramColorTracker()
        tracker.scan(Array("abc\u{1b}]1".utf8))
        XCTAssertFalse(tracker.programSetColors)
        tracker.scan(Array("1;#000000\u{07}".utf8))
        XCTAssertTrue(tracker.programSetColors)
        tracker.scan(Array("text\u{1b}".utf8))
        tracker.scan(Array("c".utf8))
        XCTAssertFalse(tracker.programSetColors, "A reset split across chunks is seen")
    }

    func testColorTrackerIgnoresQueriesAndOtherSequences() {
        var tracker = ProgramColorTracker()
        tracker.scan(Array("\u{1b}]10;?\u{07}\u{1b}]11;?\u{07}".utf8))
        tracker.scan(Array("\u{1b}]0;title\u{07}\u{1b}]12;red\u{07}\u{1b}[31mred".utf8))
        XCTAssertFalse(tracker.programSetColors)
    }

    // MARK: Helpers

    private func feed(_ text: String, to view: TerminalView, _ coordinator: RemoteTerminalView.Coordinator) {
        view.feed(text: text)
        coordinator.programColors.scan(Array(text.utf8))
    }

    private func makePane(fitsToScreen: Bool,
                          palette: TerminalAppearancePalette? = nil) -> (TerminalView, RemoteTerminalView.Coordinator) {
        let route = TerminalRoute(
            connectionID: SavedConnectionID(relayOrigin: "https://relay.example", accountID: UUID(), hostID: UUID()),
            workspaceID: UUID(), groupID: UUID(), tabID: UUID(), sessionID: UUID(), title: "Shell")
        let state = TerminalSurfaceState(route: route)
        let representable = RemoteTerminalView(state: state, fitsToScreen: fitsToScreen, palette: palette,
                                               onInput: { _ in }, onPasteImage: { _ in },
                                               onResize: { _, _ in }, onResync: { _ in })
        let coordinator = RemoteTerminalView.Coordinator(parent: representable)
        let view: TerminalView = ClipboardTerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        view.automaticallyResizesTerminal = false
        view.acceptsUserInput = false
        view.usesIndependentViewport = true
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.resize(cols: 120, rows: 30)
        view.layoutIfNeeded()
        addTeardownBlock { await MainActor.run { view.updateUiClosed() } }
        return (view, coordinator)
    }
}
