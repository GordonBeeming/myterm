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

    /// Whether something other than this palette changed the default colors. SwiftTerm's own
    /// defaults come back after a terminal reset, so they do not count as a program's choice.
    static func programChangedColors(foreground: UIColor, background: UIColor,
                                     applied: TerminalAppearancePalette) -> Bool {
        let foregroundChanged = !sameColor(foreground, applied.foreground)
            && !sameColor(foreground, dark.foreground)
        let backgroundChanged = background.cgColor.alpha > 0 && !sameColor(background, dark.background)
        return foregroundChanged || backgroundChanged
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
