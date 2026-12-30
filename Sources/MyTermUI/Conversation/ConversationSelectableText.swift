import MyTermCore
import SwiftUI
#if os(macOS)
import AppKit
typealias ConversationPlatformFont = NSFont
typealias ConversationPlatformColor = NSColor
#else
import UIKit
typealias ConversationPlatformFont = UIFont
typealias ConversationPlatformColor = UIColor
#endif

/// A whole message as one attributed string, so one drag selects across all of it. Block styling
/// that text attributes cannot express is marked for the layout manager to draw.
struct ConversationAttributedText {
    static let marker = NSAttributedString.Key("MyTermListMarker")
    static let decoration = NSAttributedString.Key("MyTermBlockDecoration")
    /// Over all the text of one row of a table.
    static let tableRow = NSAttributedString.Key("MyTermTableRow")
    /// What copying gives in place of the text, as for the newline that ends a table cell.
    static let copied = NSAttributedString.Key("MyTermCopied")
    /// On the empty line that sets a table apart from what follows, since a table has no spacing.
    private static let tableGap = NSAttributedString.Key("MyTermTableGap")
    /// Holds an empty cell's place.
    private static let emptyCell = "\u{200B}"

    /// One per block, so two neighbouring blocks of a kind are drawn apart.
    final class Decoration: NSObject {
        enum Kind { case code, quote, rule }
        let kind: Kind
        init(_ kind: Kind) { self.kind = kind }
    }

    /// Dynamic Type's factor over the design sizes.
    var scale: CGFloat = 1
    /// Without somewhere to open them, file links are plain text that says which file.
    var linksFiles = true
    /// Off for text that goes to another app, whose background is not this theme's.
    var usesTheme = true

    private static let gap: CGFloat = 10
    private static let indent: CGFloat = 20
    static let codePadding: CGFloat = 10

    func answer(_ blocks: [ConversationMarkdownBlock]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        append(blocks, to: result, inset: 0, color: Theme.textPrimary)
        if result.length > 0, result.attribute(Self.tableGap, at: result.length - 1, effectiveRange: nil) != nil {
            result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1))
        }
        // The last newline would be an empty line at the end of the view.
        if result.length > 0 { result.deleteCharacters(in: NSRange(location: result.length - 1, length: 1)) }
        return result
    }

    func plain(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: font(ConversationMetrics.body), .foregroundColor: ConversationPlatformColor(Theme.textPrimary),
        ])
    }

    /// What copying `range` puts on the pasteboard: the words, list markers and newlines.
    static func copyText(_ text: NSAttributedString, range: NSRange) -> String {
        var result = ""
        text.enumerateAttributes(in: range) { attributes, piece, _ in
            var part = (text.string as NSString).substring(with: piece)
            if let copied = attributes[copied] as? String { part = copied }
            if let depth = attributes[marker] as? Int {
                part = part.replacingOccurrences(of: "\t", with: " ")
                // Only where the marker itself was selected from its start.
                if piece.location == 0 || (text.string as NSString).character(at: piece.location - 1) == 10 {
                    part = String(repeating: "  ", count: depth) + part
                }
            }
            result += part
        }
        return result.replacingOccurrences(of: "\u{2028}", with: "\n")
    }

    // MARK: Blocks

    private func append(_ blocks: [ConversationMarkdownBlock], to result: NSMutableAttributedString,
                        inset: CGFloat, color: Color) {
        for block in blocks {
            switch block {
            case .paragraph(let content):
                result.append(line(content, size: ConversationMetrics.body, color: color, style: style(inset)))
            case .heading(let level, let content):
                result.append(line(content, size: ConversationMetrics.body + CGFloat(max(0, 4 - level)),
                                   weight: .semibold, color: color, style: style(inset)))
            case .list(let list):
                append(list, to: result, depth: 0, inset: inset, color: color)
            case .code(_, let code):
                appendCode(code, to: result, inset: inset)
            case .quote(let inner):
                let start = result.length
                append(inner, to: result, inset: inset + Self.indent * 0.6, color: Theme.textSecondary)
                result.addAttribute(Self.decoration, value: Decoration(.quote),
                                    range: NSRange(location: start, length: result.length - start))
            case .table(let table):
                append(table, to: result, inset: inset, color: color)
            case .rule:
                result.append(NSAttributedString(string: "---\n", attributes: [
                    .font: font(ConversationMetrics.caption), .foregroundColor: ConversationPlatformColor.clear,
                    .paragraphStyle: style(inset), Self.decoration: Decoration(.rule),
                ]))
            }
        }
    }

    private func append(_ list: ConversationList, to result: NSMutableAttributedString, depth: Int,
                        inset: CGFloat, color: Color) {
        for (index, item) in list.items.enumerated() {
            let start = inset + CGFloat(depth) * Self.indent
            let paragraph = style(start, hanging: Self.indent, spacing: Self.gap * 0.4)
            let mark = item.isDone.map { $0 ? "☑" : "☐" } ?? (list.isOrdered ? "\(list.start + index)." : "•")
            result.append(NSAttributedString(string: mark + "\t", attributes: [
                .font: font(ConversationMetrics.body), .foregroundColor: ConversationPlatformColor(Theme.textTertiary),
                .paragraphStyle: paragraph, Self.marker: depth,
            ]))
            result.append(line(item.content, size: ConversationMetrics.body, color: color, style: paragraph))
            if let children = item.children {
                append(children, to: result, depth: depth + 1, inset: inset, color: color)
            }
        }
        // The list as a whole is set apart like any other block.
        if depth == 0, result.length > 0 {
            let last = (result.string as NSString).paragraphRange(for: NSRange(location: result.length - 1, length: 0))
            if let paragraph = result.attribute(.paragraphStyle, at: last.location, effectiveRange: nil)
                as? NSParagraphStyle, let spaced = paragraph.mutableCopy() as? NSMutableParagraphStyle {
                spaced.paragraphSpacing = Self.gap
                result.addAttribute(.paragraphStyle, value: spaced, range: last)
            }
        }
    }

    private func append(_ table: ConversationTable, to result: NSMutableAttributedString, inset: CGFloat,
                        color: Color) {
        let contents = [table.header] + table.rows
        let cells = contents.enumerated().map { row, cells in
            cells.map { content in
                line(content.isEmpty ? [ConversationInline(Self.emptyCell)] : content, size: ConversationMetrics.body,
                     weight: row == 0 ? .semibold : .regular, color: color, style: NSParagraphStyle())
            }
        }
        let grid = ConversationTextTable(cells: cells, columns: table.alignments.count, inset: inset,
                                         usesTheme: usesTheme)
        // Inside a quote, a cell around the table keeps it clear of the quote's bar. It cannot be a
        // plain block: a table's drawing takes any block around it for a cell.
        var around: [NSTextBlock] = []
        if inset > 0 {
            let outer = NSTextTable()
            outer.numberOfColumns = 1
            let block = NSTextTableBlock(table: outer, startingRow: 0, rowSpan: 1, startingColumn: 0, columnSpan: 1)
            block.setWidth(inset, type: ConversationTextTable.points, for: .padding)
            around = [block]
        }
        for (row, texts) in cells.enumerated() {
            let start = result.length
            for (column, text) in texts.enumerated() {
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = around + [grid.cell(row: row, column: column, width: grid.natural[column])]
                paragraph.alignment = switch table.alignments[column] {
                case .natural: .natural
                case .left: .left
                case .center: .center
                case .right: .right
                }
                let cell = NSMutableAttributedString(attributedString: text)
                cell.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: cell.length))
                let end = cell.length - 1
                if contents[row][column].isEmpty {
                    cell.addAttribute(Self.copied, value: "", range: NSRange(location: 0, length: end))
                }
                cell.addAttribute(Self.copied, value: column == texts.count - 1 ? "\n" : "\t",
                                  range: NSRange(location: end, length: 1))
                result.append(cell)
            }
            result.addAttribute(Self.tableRow, value: row,
                                range: NSRange(location: start, length: result.length - start))
        }
        let gap = NSMutableParagraphStyle()
        gap.minimumLineHeight = Self.gap
        gap.maximumLineHeight = Self.gap
        result.append(NSAttributedString(string: "\n", attributes: [
            .font: font(1), .paragraphStyle: gap, Self.tableGap: true,
        ]))
    }

    private func appendCode(_ code: String, to result: NSMutableAttributedString, inset: CGFloat) {
        let decoration = Decoration(.code)
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, text) in lines.enumerated() {
            let paragraph = style(inset + Self.codePadding, spacing: 0)
            paragraph.tailIndent = -Self.codePadding
            if index == 0 { paragraph.paragraphSpacingBefore = Self.codePadding }
            // The room below the last line holds the block's padding and the gap after it.
            if index == lines.count - 1 { paragraph.paragraphSpacing = Self.codePadding + Self.gap }
            result.append(NSAttributedString(string: text + "\n", attributes: [
                .font: font(ConversationMetrics.small, mono: true),
                .foregroundColor: ConversationPlatformColor(Theme.textPrimary),
                .paragraphStyle: paragraph, Self.decoration: decoration,
            ]))
        }
    }

    private func line(_ content: [ConversationInline], size: CGFloat, weight: Font.Weight = .regular,
                      color: Color, style: NSParagraphStyle) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for inline in content {
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(inline.isCode ? size - 1 : size, weight: inline.isBold ? .bold : weight,
                            mono: inline.isCode, italic: inline.isItalic),
                .foregroundColor: ConversationPlatformColor(color), .paragraphStyle: style,
            ]
            if inline.isCode { attributes[.backgroundColor] = ConversationPlatformColor(Theme.controlFill) }
            if inline.isStruck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = inline.link {
                if !link.isFileURL || linksFiles { attributes[.link] = link }
                #if os(macOS)
                // The words are the agent's, so the pointer shows where a link really goes.
                attributes[.toolTip] = link.isFileURL ? link.path(percentEncoded: false) : link.absoluteString
                #endif
            }
            // A line break inside a block must not start a new paragraph.
            result.append(NSAttributedString(string: inline.text.replacingOccurrences(of: "\n", with: "\u{2028}"),
                                             attributes: attributes))
        }
        result.append(NSAttributedString(string: "\n", attributes: [.font: font(size), .paragraphStyle: style]))
        return result
    }

    private func style(_ inset: CGFloat, hanging: CGFloat = 0, spacing: CGFloat = gap) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = inset
        style.headIndent = inset + hanging
        style.paragraphSpacing = spacing
        if hanging > 0 { style.tabStops = [NSTextTab(textAlignment: .left, location: inset + hanging)] }
        return style
    }

    private func font(_ size: CGFloat, weight: Font.Weight = .regular, mono: Bool = false,
                      italic: Bool = false) -> ConversationPlatformFont {
        let size = size * scale
        let platformWeight: ConversationPlatformFont.Weight = switch weight {
        case .bold: .bold
        case .semibold: .semibold
        case .medium: .medium
        default: .regular
        }
        let family = mono ? "Geist Mono" : "Geist"
        var font = mono ? ConversationPlatformFont.monospacedSystemFont(ofSize: size, weight: platformWeight)
            : ConversationPlatformFont.systemFont(ofSize: size, weight: platformWeight)
        #if os(macOS)
        let bundled = NSFontDescriptor(fontAttributes: [
            .family: family, .traits: [NSFontDescriptor.TraitKey.weight: platformWeight.rawValue],
        ])
        if NSFontManager.shared.availableFontFamilies.contains(family),
           let custom = NSFont(descriptor: bundled, size: size) {
            font = custom
        }
        if italic, let slanted = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) {
            font = slanted
        }
        #else
        if UIFont.familyNames.contains(family) {
            font = UIFont(descriptor: UIFontDescriptor(fontAttributes: [
                .family: family, .traits: [UIFontDescriptor.TraitKey.weight: platformWeight.rawValue],
            ]), size: size)
        }
        if italic, let slanted = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)) {
            font = UIFont(descriptor: slanted, size: size)
        }
        #endif
        return font
    }
}

/// Draws what a run of attributed text cannot: a code block's panel, a quote's bar and a rule.
final class ConversationLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        drawDecorations(forGlyphRange: glyphsToShow, at: origin)
        super.drawBackground(forGlyphRange: withWholeRows(glyphsToShow), at: origin)
    }

    /// A view may draw in strips, asking for the text in each. A cell taller than its text reaches
    /// strips its text is not in, so its box is drawn wherever any of its row is.
    private func withWholeRows(_ glyphs: NSRange) -> NSRange {
        guard let storage = textStorage, storage.length > 0 else { return glyphs }
        var range = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        // A strip can end in a row's edge, before the text next to it.
        let ends = [max(0, range.location - 1), min(storage.length - 1, NSMaxRange(range))]
        for end in ends {
            var row = NSRange()
            guard storage.attribute(ConversationAttributedText.tableRow, at: end, longestEffectiveRange: &row,
                                    in: NSRange(location: 0, length: storage.length)) != nil else { continue }
            range = NSUnionRange(range, row)
        }
        return glyphRange(forCharacterRange: range, actualCharacterRange: nil)
    }

    private func drawDecorations(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        guard let storage = textStorage, let container = textContainers.first else { return }
        let shown = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        let key = ConversationAttributedText.decoration
        storage.enumerateAttribute(key, in: shown) { value, range, _ in
            guard let decoration = value as? ConversationAttributedText.Decoration else { return }
            var whole = range
            _ = storage.attribute(key, at: range.location, longestEffectiveRange: &whole,
                                  in: NSRange(location: 0, length: storage.length))
            var rect = CGRect.null
            enumerateLineFragments(forGlyphRange: glyphRange(forCharacterRange: whole, actualCharacterRange: nil)) {
                fragment, _, _, _, _ in rect = rect.union(fragment)
            }
            guard !rect.isNull else { return }
            rect = rect.offsetBy(dx: origin.x, dy: origin.y)
            rect.origin.x = origin.x
            rect.size.width = container.size.width
            draw(decoration.kind, in: rect, endsText: NSMaxRange(whole) >= storage.length)
        }
    }

    private func draw(_ kind: ConversationAttributedText.Decoration.Kind, in rect: CGRect, endsText: Bool) {
        switch kind {
        case .code:
            var panel = rect
            // The last line's spacing includes the gap to what follows, except at the very end.
            if !endsText { panel.size.height -= ConversationAttributedText.codePadding }
            panel = panel.insetBy(dx: 0.5, dy: -2)
            fill(panel, radius: Theme.Radius.control, color: Theme.surface)
            stroke(panel, radius: Theme.Radius.control, color: Theme.hairline)
        case .quote:
            fill(CGRect(x: rect.minX, y: rect.minY, width: 2, height: max(0, rect.height - 10)), radius: 1,
                 color: Theme.hairlineStrong)
        case .rule:
            fill(CGRect(x: rect.minX, y: rect.minY + 6, width: rect.width, height: 1), radius: 0,
                 color: Theme.hairlineStrong)
        }
    }

    private func fill(_ rect: CGRect, radius: CGFloat, color: Color) {
        ConversationPlatformColor(color).setFill()
        #if os(macOS)
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        #else
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
        #endif
    }

    private func stroke(_ rect: CGRect, radius: CGFloat, color: Color) {
        ConversationPlatformColor(color).setStroke()
        #if os(macOS)
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).stroke()
        #else
        UIBezierPath(roundedRect: rect, cornerRadius: radius).stroke()
        #endif
    }
}

/// The text view's size for a width, measured apart from the view so asking changes nothing.
@MainActor
enum ConversationTextMeasure {
    static let verticalInset: CGFloat = 3

    static func size(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        let storage = NSTextStorage(attributedString: ConversationTextTable.fit(text, width: width).text)
        let manager = ConversationLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        let used = manager.usedRect(for: container)
        return CGSize(width: ceil(used.maxX), height: ceil(used.maxY) + verticalInset * 2)
    }

    /// Where each code block is drawn in a view of this width, and its code.
    static func codeBlocks(_ text: NSAttributedString, width: CGFloat) -> [(frame: CGRect, code: String)] {
        let key = ConversationAttributedText.decoration
        var ranges: [NSRange] = []
        text.enumerateAttribute(key, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if (value as? ConversationAttributedText.Decoration)?.kind == .code { ranges.append(range) }
        }
        guard !ranges.isEmpty, width > 0 else { return [] }
        let storage = NSTextStorage(attributedString: ConversationTextTable.fit(text, width: width).text)
        let manager = ConversationLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return ranges.map { range in
            var rect = CGRect.null
            manager.enumerateLineFragments(
                forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            ) { fragment, _, _, _, _ in rect = rect.union(fragment) }
            return (CGRect(x: 0, y: rect.minY + verticalInset, width: width, height: rect.height),
                    code(in: text, range: range))
        }
    }

    /// The code block holding `index`, if it is in one.
    static func code(in text: NSAttributedString, at index: Int) -> String? {
        guard index >= 0, index < text.length else { return nil }
        var range = NSRange()
        let value = text.attribute(ConversationAttributedText.decoration, at: index, longestEffectiveRange: &range,
                                   in: NSRange(location: 0, length: text.length))
        guard (value as? ConversationAttributedText.Decoration)?.kind == .code else { return nil }
        return code(in: text, range: range)
    }

    static func code(in text: NSAttributedString, range: NSRange) -> String {
        var code = (text.string as NSString).substring(with: range)
        if code.hasSuffix("\n") { code.removeLast() }
        return code
    }

    /// The offered width, or the text's own where it should not take more than it needs.
    static func fitting(_ text: NSAttributedString, proposed: CGFloat?, hugs: Bool) -> CGSize {
        let width = proposed.map { $0.isFinite ? max(0, $0) : 10_000 } ?? 10_000
        let used = size(text, width: width)
        return CGSize(width: hugs || width == 10_000 ? used.width : width, height: used.height)
    }
}

/// One message's text, selectable as a whole.
struct ConversationSelectableText: View {
    let text: NSAttributedString
    /// What "Copy Message" puts on the pasteboard.
    let source: ConversationCopy
    var hugs = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ConversationTextRepresentable(text: text, source: source, hugs: hugs, open: { openURL($0) })
    }
}

#if os(macOS)
final class ConversationNSTextView: NSTextView {
    private var source: NSAttributedString?
    /// The widths the shown tables have, or nothing before the text is shown.
    private var columns: [[CGFloat]]?

    override func copy(_ sender: Any?) {
        guard let storage = textStorage, selectedRange().length > 0 else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ConversationAttributedText.copyText(storage, range: selectedRange()),
                                       forType: .string)
    }

    static func make() -> ConversationNSTextView {
        let storage = NSTextStorage()
        let manager = ConversationLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let view = ConversationNSTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 0, height: ConversationTextMeasure.verticalInset)
        view.linkTextAttributes = [
            .foregroundColor: NSColor(Theme.accent), .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        return view
    }

    /// Replaces the text, keeping a selection that the new text still has, as while an answer streams.
    func show(_ text: NSAttributedString) {
        guard source?.isEqual(to: text) != true else { return }
        source = text
        columns = nil
        fit()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let isResized = newSize.width != frame.width
        super.setFrameSize(newSize)
        if isResized { fit() }
    }

    /// Only a table's columns depend on the width, so other text is left as it is.
    private func fit() {
        guard let storage = textStorage, let source else { return }
        let fitted = ConversationTextTable.fit(source, width: frame.width)
        guard columns != fitted.columns else { return }
        columns = fitted.columns
        let selection = selectedRange()
        let selected = selection.length > 0 ? (string as NSString).substring(with: selection) : nil
        storage.setAttributedString(fitted.text)
        if let selected, NSMaxRange(selection) <= storage.length,
           (string as NSString).substring(with: selection) == selected {
            setSelectedRange(selection)
        } else {
            setSelectedRange(NSRange(location: 0, length: 0))
        }
    }
}

private struct ConversationTextRepresentable: NSViewRepresentable {
    let text: NSAttributedString
    let source: ConversationCopy
    let hugs: Bool
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> ConversationNSTextView {
        let view = ConversationNSTextView.make()
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: ConversationNSTextView, context: Context) {
        context.coordinator.parent = self
        view.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ConversationNSTextView, context: Context) -> CGSize? {
        ConversationTextMeasure.fitting(text, proposed: proposal.width, hugs: hugs)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ConversationTextRepresentable

        init(_ parent: ConversationTextRepresentable) { self.parent = parent }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            parent.open(url)
            return true
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            let item = NSMenuItem(title: "Copy Message", action: #selector(copyMessage), keyEquivalent: "")
            item.target = self
            menu.insertItem(item, at: 0)
            if let code = view.textStorage.flatMap({ ConversationTextMeasure.code(in: $0, at: charIndex) }) {
                let item = NSMenuItem(title: "Copy Code", action: #selector(copyCode), keyEquivalent: "")
                item.target = self
                item.representedObject = code
                menu.insertItem(item, at: 1)
            }
            return menu
        }

        @objc private func copyCode(_ item: NSMenuItem) {
            guard let code = item.representedObject as? String else { return }
            ConversationCopy(plain: code).write()
        }

        @objc private func copyMessage() { parent.source.write() }
    }
}
#else
private final class ConversationUITextView: UITextView {
    private var source: NSAttributedString?
    /// The widths the shown tables have, or nothing before the text is shown.
    private var columns: [[CGFloat]]?
    private var fittedWidth: CGFloat = 0

    func show(_ text: NSAttributedString) {
        guard source?.isEqual(to: text) != true else { return }
        source = text
        columns = nil
        fit()
    }

    override func layoutSubviews() {
        if bounds.width != fittedWidth { fit() }
        super.layoutSubviews()
    }

    /// Only a table's columns depend on the width, so other text is left as it is.
    private func fit() {
        guard let source else { return }
        fittedWidth = bounds.width
        let fitted = ConversationTextTable.fit(source, width: bounds.width)
        guard columns != fitted.columns else { return }
        columns = fitted.columns
        let selection = selectedRange
        textStorage.setAttributedString(fitted.text)
        if NSMaxRange(selection) <= textStorage.length { selectedRange = selection }
    }

    override func copy(_ sender: Any?) {
        guard selectedRange.length > 0 else { return }
        UIPasteboard.general.string = ConversationAttributedText.copyText(textStorage, range: selectedRange)
    }
}

private struct ConversationTextRepresentable: UIViewRepresentable {
    let text: NSAttributedString
    let source: ConversationCopy
    let hugs: Bool
    let open: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ConversationUITextView {
        let storage = NSTextStorage()
        let manager = ConversationLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        let view = ConversationUITextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: ConversationTextMeasure.verticalInset, left: 0,
                                               bottom: ConversationTextMeasure.verticalInset, right: 0)
        view.linkTextAttributes = [
            .foregroundColor: UIColor(Theme.accent), .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: ConversationUITextView, context: Context) {
        context.coordinator.parent = self
        view.show(text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ConversationUITextView, context: Context) -> CGSize? {
        ConversationTextMeasure.fitting(text, proposed: proposal.width, hugs: hugs)
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ConversationTextRepresentable

        init(_ parent: ConversationTextRepresentable) { self.parent = parent }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                      defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [parent] _ in parent.open(url) }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            var actions = suggestedActions
            actions.append(UIAction(title: "Copy Message") { [parent] _ in parent.source.write() })
            if let code = ConversationTextMeasure.code(in: textView.textStorage, at: range.location) {
                actions.append(UIAction(title: "Copy Code") { _ in ConversationCopy(plain: code).write() })
            }
            return UIMenu(children: actions)
        }
    }
}
#endif
