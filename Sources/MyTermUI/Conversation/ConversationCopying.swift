import MyTermCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What copying a message or a block puts on the pasteboard.
struct ConversationCopy: Equatable {
    /// The markdown of a reply, a message's own text, or a code block's code.
    var plain: String
    /// Set for a reply, so a rich editor keeps its headings, lists and code.
    var html: String?

    private static let pageWidth: CGFloat = 468

    static func message(_ text: String) -> ConversationCopy { ConversationCopy(plain: text) }

    static func reply(_ markdown: String) -> ConversationCopy {
        ConversationCopy(plain: markdown, html: ConversationHTML.document(ConversationMarkdown.blocks(markdown)))
    }

    @MainActor
    func write() {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(plain, forType: .string)
        if let html { pasteboard.setString(html, forType: .html) }
        if let rtf { pasteboard.setData(rtf, forType: .rtf) }
        #else
        var item: [String: Any] = [UTType.utf8PlainText.identifier: plain]
        if let html { item[UTType.html.identifier] = html }
        if let rtf { item[UTType.rtf.identifier] = rtf }
        UIPasteboard.general.items = [item]
        #endif
    }

    /// Without the theme's colours, which would be unreadable on another app's background.
    @MainActor var rtf: Data? {
        guard html != nil else { return nil }
        let answer = ConversationAttributedText(usesTheme: false).answer(ConversationMarkdown.blocks(plain))
        // About the text of a page, since the width it is pasted into is not known.
        let text = NSMutableAttributedString(
            attributedString: ConversationTextTable.fit(answer, width: Self.pageWidth).text)
        let whole = NSRange(location: 0, length: text.length)
        text.removeAttribute(.foregroundColor, range: whole)
        text.removeAttribute(.backgroundColor, range: whole)
        text.enumerateAttribute(ConversationAttributedText.decoration, in: whole) { value, range, _ in
            // A rule's dashes are only invisible inside this app.
            if (value as? ConversationAttributedText.Decoration)?.kind == .rule {
                text.addAttribute(.foregroundColor, value: ConversationPlatformColor.gray, range: range)
            }
        }
        return try? text.data(from: whole, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    }
}

/// The parsed answer as HTML, which keeps the structure an attributed string cannot say.
enum ConversationHTML {
    static func document(_ blocks: [ConversationMarkdownBlock]) -> String {
        "<meta charset=\"utf-8\">" + body(blocks)
    }

    static func body(_ blocks: [ConversationMarkdownBlock]) -> String {
        blocks.map { block in
            switch block {
            case .paragraph(let content): "<p>\(inline(content))</p>"
            case .heading(let level, let content): "<h\(level)>\(inline(content))</h\(level)>"
            case .list(let list): self.list(list)
            case .code(_, let code): "<pre><code>\(escaped(code))</code></pre>"
            case .quote(let inner): "<blockquote>\(body(inner))</blockquote>"
            case .table(let table): self.table(table)
            case .rule: "<hr>"
            }
        }.joined()
    }

    private static func table(_ table: ConversationTable) -> String {
        func row(_ cells: [[ConversationInline]], _ tag: String) -> String {
            "<tr>" + zip(cells, table.alignments).map { content, alignment in
                let align = switch alignment {
                case .natural: ""
                case .left: " style=\"text-align:left\""
                case .center: " style=\"text-align:center\""
                case .right: " style=\"text-align:right\""
                }
                return "<\(tag)\(align)>\(inline(content))</\(tag)>"
            }.joined() + "</tr>"
        }
        let rows = table.rows.map { row($0, "td") }.joined()
        return "<table><thead>\(row(table.header, "th"))</thead><tbody>\(rows)</tbody></table>"
    }

    private static func list(_ list: ConversationList) -> String {
        let tag = list.isOrdered ? "ol" : "ul"
        let start = list.isOrdered && list.start != 1 ? " start=\"\(list.start)\"" : ""
        let items = list.items.map { "<li>\($0.isDone.map { $0 ? "☑ " : "☐ " } ?? "")\(inline($0.content))\($0.children.map(self.list) ?? "")</li>" }
        return "<\(tag)\(start)>\(items.joined())</\(tag)>"
    }

    private static func inline(_ content: [ConversationInline]) -> String {
        content.map { run in
            var html = escaped(run.text).replacingOccurrences(of: "\n", with: "<br>")
            if run.isCode { html = "<code>\(html)</code>" }
            if run.isItalic { html = "<em>\(html)</em>" }
            if run.isStruck { html = "<del>\(html)</del>" }
            if run.isBold { html = "<strong>\(html)</strong>" }
            if let link = run.link { html = "<a href=\"\(escaped(link.absoluteString))\">\(html)</a>" }
            return html
        }.joined()
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Copy, then say so in place for a moment.
struct ConversationCopyButton: View {
    let label: String
    let copy: () -> ConversationCopy
    /// The pointer is over the block this copies.
    let isOverBlock: Bool
    @State private var isCopied = false
    @FocusState private var isFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            copy().write()
            show(true)
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                show(false)
            }
        } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc").accessibilityHidden(true)
                if isCopied { Text("Copied") }
            }
            .conversationFont(ConversationMetrics.caption)
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, Theme.Spacing.sm)
            .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
            .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip).strokeBorder(Theme.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($isFocused)
        // Nearly clear, not removed: the keyboard and VoiceOver reach it without a pointer.
        .opacity(isOverBlock || isFocused || isCopied ? 1 : 0.011)
        .help(label)
        .accessibilityLabel(isCopied ? "Copied" : label)
    }

    private func show(_ copied: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { isCopied = copied }
    }
}
