import MyTermCore
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A table in an answer. The text system shares out width without regard to words, splitting short
/// ones to give a long column more, so the columns are sized here once the width is known.
final class ConversationTextTable: NSTextTable {
    #if os(macOS)
    static let points = NSTextBlock.ValueType.absoluteValueType
    #else
    static let points = NSTextBlock.ValueType.absolute
    #endif
    static let padding: CGFloat = 6
    /// Longer words, such as paths, may be split.
    static let widestWord: CGFloat = 120

    /// What each column needs to keep every cell on one line.
    private(set) var natural: [CGFloat] = []
    /// What each column needs to keep its words whole.
    private(set) var narrowest: [CGFloat] = []
    /// The room kept free on both sides, as inside a quote.
    private(set) var inset: CGFloat = 0
    private var usesTheme = true

    convenience init(cells: [[NSAttributedString]], columns: Int, inset: CGFloat, usesTheme: Bool) {
        var natural = [CGFloat](repeating: 1, count: columns)
        var narrowest = natural
        for row in cells {
            for (column, text) in row.enumerated() {
                natural[column] = max(natural[column], ceil(text.size().width))
                let string = text.string as NSString
                var start = 0
                while start < string.length {
                    let space = string.rangeOfCharacter(from: .whitespacesAndNewlines, range: NSRange(
                        location: start, length: string.length - start))
                    let end = space.location == NSNotFound ? string.length : space.location
                    if end > start {
                        let word = text.attributedSubstring(from: NSRange(location: start, length: end - start))
                        narrowest[column] = max(narrowest[column], min(Self.widestWord, ceil(word.size().width)))
                    }
                    start = max(end, start) + 1
                }
            }
        }
        self.init(natural: natural, narrowest: narrowest, inset: inset, usesTheme: usesTheme)
        size(columns: natural)
    }

    private convenience init(natural: [CGFloat], narrowest: [CGFloat], inset: CGFloat, usesTheme: Bool) {
        self.init()
        self.natural = natural
        self.narrowest = narrowest
        self.inset = inset
        self.usesTheme = usesTheme
        numberOfColumns = natural.count
        collapsesBorders = true
    }

    private var edges: CGFloat { CGFloat(natural.count) * (Self.padding * 2 + 1) + 2 }

    private func size(columns: [CGFloat]) {
        setContentWidth(columns.reduce(edges, +), type: Self.points)
    }

    func cell(row: Int, column: Int, width: CGFloat) -> NSTextTableBlock {
        let block = NSTextTableBlock(table: self, startingRow: row, rowSpan: 1, startingColumn: column, columnSpan: 1)
        block.setWidth(Self.padding, type: Self.points, for: .padding)
        block.setWidth(1, type: Self.points, for: .border)
        block.setContentWidth(width, type: Self.points)
        block.setBorderColor(usesTheme ? ConversationPlatformColor(Theme.hairline) : .gray)
        if row == 0, usesTheme { block.backgroundColor = ConversationPlatformColor(Theme.controlFill) }
        return block
    }

    /// Column widths that fit `width`. Columns short of room share it evenly, so short ones stay on
    /// one line and the long ones wrap.
    func columns(fitting width: CGFloat) -> [CGFloat] {
        let room = max(CGFloat(natural.count), width - inset * 2 - edges)
        guard natural.reduce(0, +) > room else { return natural }
        let least = narrowest.reduce(0, +)
        guard least < room else { return narrowest.map { max(1, floor($0 * room / least)) } }
        var columns = narrowest
        var spare = room - least
        let needs = natural.indices.sorted { natural[$0] - narrowest[$0] < natural[$1] - narrowest[$1] }
        for (index, column) in needs.enumerated() {
            let share = floor(min(natural[column] - narrowest[column], spare / CGFloat(needs.count - index)))
            columns[column] += share
            spare -= share
        }
        return columns
    }

    /// `text` with its tables sized for `width`, and the widths they got. The text itself is not
    /// changed, since one is measured at several widths while it is on screen at another.
    static func fit(_ text: NSAttributedString, width: CGFloat) -> (text: NSAttributedString, columns: [[CGFloat]]) {
        var result: NSMutableAttributedString?
        var columns: [[CGFloat]] = []
        var current: (from: ConversationTextTable, to: ConversationTextTable)?
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let style = value as? NSParagraphStyle, let old = style.textBlocks.last as? NSTextTableBlock,
                  let table = old.table as? ConversationTextTable,
                  let new = style.mutableCopy() as? NSMutableParagraphStyle else { return }
            if current?.from !== table {
                let widths = table.columns(fitting: width)
                let sized = ConversationTextTable(natural: table.natural, narrowest: table.narrowest,
                                                  inset: table.inset, usesTheme: table.usesTheme)
                sized.size(columns: widths)
                current = (table, sized)
                columns.append(widths)
            }
            guard let sized = current?.to, let widths = columns.last else { return }
            new.textBlocks = style.textBlocks.dropLast() + [
                sized.cell(row: old.startingRow, column: old.startingColumn, width: widths[old.startingColumn]),
            ]
            let copy = result ?? NSMutableAttributedString(attributedString: text)
            copy.addAttribute(.paragraphStyle, value: new, range: range)
            result = copy
        }
        return (result ?? text, columns)
    }
}
