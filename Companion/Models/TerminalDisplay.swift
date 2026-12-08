import CoreGraphics
import SwiftUI
import UIKit

/// The `@AppStorage` keys of the per-device terminal display settings. Each one is off by default,
/// and with it off the terminal draws exactly as it did before the setting existed.
enum CompanionTerminalSettings {
    /// View-only terminals shrink their text so the controller's columns fit the pane's width.
    static let fitsTerminalToScreenKey = "fitsTerminalToScreen"
    /// The terminal's default colors follow the device's light or dark appearance.
    static let matchesDeviceAppearanceKey = "matchesDeviceAppearance"
}

/// Chooses the text size at which a view-only terminal shows every column of the controller's grid.
///
/// The Mac's grid does not change: only this device's text size does. The terminal never grows past
/// the size the person chose, and below `minimumFontSize` it keeps that minimum and scrolls sideways.
enum TerminalFontFit {
    /// The smallest size the text size stepper offers, so a fitted terminal is never harder to read
    /// than one the person shrank by hand.
    static let minimumFontSize: CGFloat = 8
    static let step: CGFloat = 0.5

    /// - Parameter cellWidth: the width of one terminal cell at a given font size, measured the way
    ///   the terminal view measures it.
    static func fontSize(availableWidth: CGFloat, columns: Int, preferred: CGFloat,
                         minimum: CGFloat = minimumFontSize,
                         cellWidth: (CGFloat) -> CGFloat) -> CGFloat {
        guard availableWidth > 0, columns > 0, preferred > minimum else { return preferred }
        var size = preferred
        while size > minimum {
            if CGFloat(columns) * cellWidth(size) <= availableWidth { return size }
            size -= step
        }
        return minimum
    }

    /// Matches SwiftTerm's `computeFontDimensions`: the width of "W", snapped up to the pixel grid.
    static func measuredCellWidth(fontSize: CGFloat, displayScale: CGFloat) -> CGFloat {
        let font = UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let width = ("W" as NSString).size(withAttributes: [.font: font]).width
        let scale = max(displayScale, 1)
        return max(1, ceil(width * scale) / scale)
    }

    /// The text size a terminal view uses. With fitting off, or while this device has control and
    /// so sizes the grid itself, it is the size the person chose.
    static func effectiveFontSize(preferred: CGFloat, fitsToScreen: Bool, hasControl: Bool,
                                  availableWidth: CGFloat, columns: Int,
                                  cellWidth: (CGFloat) -> CGFloat) -> CGFloat {
        guard fitsToScreen, !hasControl else { return preferred }
        return fontSize(availableWidth: availableWidth, columns: columns, preferred: preferred,
                        cellWidth: cellWidth)
    }
}

/// Decides when a terminal shows the "Scroll sideways" hint.
enum TerminalScrollHint {
    /// `nil` means this view cannot decide. One pane's state can have more than one terminal view,
    /// and a view that is not laid out on screen has a width of zero, so every grid looks too wide for it.
    static func showsHint(contentWidth: CGFloat, boundsWidth: CGFloat, offsetX: CGFloat,
                          isInWindow: Bool) -> Bool? {
        guard isInWindow, boundsWidth > 0 else { return nil }
        return contentWidth > boundsWidth + 1 && offsetX < 1
    }
}

/// Watches terminal output for a program setting its default colors.
///
/// OSC 10 and OSC 11 set the default text and background colors. `ESC c` resets the terminal,
/// which puts SwiftTerm's own defaults back. The output, not the colors, decides, because a
/// program can choose a color that matches a default.
struct ProgramColorTracker {
    /// A program set the default text color: the first color of OSC 10.
    private(set) var programSetForeground = false
    /// A program set the default background color: the first color of OSC 11, or the second of OSC 10.
    private(set) var programSetBackground = false
    var programSetColors: Bool { programSetForeground || programSetBackground }
    /// The end of the last chunk, so a sequence split across chunks is still seen.
    private var tail: [UInt8] = []

    private static let escape: UInt8 = 0x1b

    mutating func scan<Bytes: Collection>(_ bytes: Bytes) where Bytes.Element == UInt8 {
        let data = tail + Array(bytes)
        var index = 0
        var incompleteAt: Int?
        while index < data.count {
            guard data[index] == Self.escape else { index += 1; continue }
            let rest = data.count - index
            if rest >= 2, data[index + 1] == UInt8(ascii: "c") {
                programSetForeground = false
                programSetBackground = false
                index += 2
                continue
            }
            if rest >= 2, data[index + 1] == UInt8(ascii: "]") {
                // ESC ] 1 0 ; or ESC ] 1 1 ; then colors separated by ";", as SwiftTerm reads them:
                // OSC 10 sets the text color, then the background, OSC 11 starts at the background.
                // A "?" asks for a color and sets nothing.
                guard rest >= 5 else { incompleteAt = index; break }
                guard data[index + 2] == UInt8(ascii: "1"),
                      data[index + 3] == UInt8(ascii: "0") || data[index + 3] == UInt8(ascii: "1"),
                      data[index + 4] == UInt8(ascii: ";")
                else {
                    index += 2
                    continue
                }
                guard let end = Self.oscEnd(in: data, from: index + 5) else {
                    // Wait for the rest, unless this is not a color sequence a program would send.
                    if rest <= Self.longestColorSequence { incompleteAt = index; break }
                    index += 2
                    continue
                }
                let first = data[index + 3] == UInt8(ascii: "0") ? 0 : 1
                for (offset, group) in data[(index + 5)..<end].split(separator: UInt8(ascii: ";")).enumerated()
                where group.first != UInt8(ascii: "?") {
                    switch first + offset {
                    case 0: programSetForeground = true
                    case 1: programSetBackground = true
                    default: break
                    }
                }
                index = end
                continue
            }
            if rest < 2 { incompleteAt = index; break }
            index += 1
        }
        tail = incompleteAt.map { Array(data[$0...]) } ?? []
    }

    /// Longer than any color sequence, so a sequence with no end is not kept for the next chunk forever.
    private static let longestColorSequence = 512

    /// Where a sequence ends: at BEL or at the ESC of ST. Nil when the end has not arrived.
    private static func oscEnd(in data: [UInt8], from start: Int) -> Int? {
        var index = start
        while index < data.count {
            if data[index] == 0x07 { return index }
            if data[index] == escape {
                return index + 1 < data.count ? index : nil
            }
            index += 1
        }
        return nil
    }

    /// A checkpoint replaces the terminal's state, and its colors are the Mac's theme.
    mutating func reset() {
        programSetForeground = false
        programSetBackground = false
        tail = []
    }
}

/// The colors a terminal uses for text and background that a program has not colored itself.
struct TerminalAppearancePalette: Equatable {
    let foreground: UIColor
    let background: UIColor
    let indicatorStyle: UIScrollView.IndicatorStyle

    /// SwiftTerm's own default colors, which the terminal has always used.
    static let dark = TerminalAppearancePalette(
        foreground: UIColor(white: 35_389 / 65_535, alpha: 1),
        background: .black,
        indicatorStyle: .white
    )
    static let light = TerminalAppearancePalette(
        foreground: UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1),
        background: .white,
        indicatorStyle: .black
    )

    /// `nil` means the terminal keeps the colors it has always had, so nothing is changed.
    static func palette(matchesDeviceAppearance: Bool, colorScheme: ColorScheme) -> TerminalAppearancePalette? {
        guard matchesDeviceAppearance else { return nil }
        return colorScheme == .light ? .light : .dark
    }

    /// Compares at SwiftTerm's 16-bit precision, because `UIColor` equality also compares color spaces.
    static func sameColor(_ first: UIColor?, _ second: UIColor) -> Bool {
        guard let first else { return false }
        func components(_ color: UIColor) -> [Int] {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return [red, green, blue].map { Int((min(max($0, 0), 1) * 65_535).rounded()) }
        }
        return components(first) == components(second)
    }

    /// The color behind the terminal's padding.
    static func paneBackground(_ palette: TerminalAppearancePalette?) -> Color {
        palette.map { Color(uiColor: $0.background) } ?? .black
    }
}
