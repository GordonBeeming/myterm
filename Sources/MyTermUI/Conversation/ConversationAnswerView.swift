import MyTermCore
import SwiftUI

struct ConversationAnswerView: View {
    let answer: ConversationAnswerEntry
    var linksFiles = false
    @State private var cache = ConversationStreamingMarkdown()
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        // A finished answer is only redrawn when it changes; a streaming one changes many times a second.
        let blocks = answer.isStreaming
            ? Self.withCaret(cache.blocks(for: answer.text))
            : ConversationMarkdown.blocks(answer.text)
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ConversationReplyText(
                text: ConversationAttributedText(scale: scale, linksFiles: linksFiles).answer(blocks),
                markdown: answer.text, offersCopy: !answer.isStreaming)
            if answer.isTruncated {
                Text("This answer was cut short to fit.")
                    .conversationFont(ConversationMetrics.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu {
            Button("Copy Message") { ConversationCopy.reply(answer.text).write() }
        }
    }

    static func withCaret(_ blocks: [ConversationMarkdownBlock]) -> [ConversationMarkdownBlock] {
        var blocks = blocks
        let caret = ConversationInline("▍")
        switch blocks.last {
        case .paragraph(let content): blocks[blocks.count - 1] = .paragraph(content + [caret])
        case .heading(let level, let content):
            blocks[blocks.count - 1] = .heading(level: level, content + [caret])
        case .code(let language, let text): blocks[blocks.count - 1] = .code(language: language, text: text + "▍")
        case .list, .quote, .table, .rule, nil: blocks.append(.paragraph([caret]))
        }
        return blocks
    }
}

/// Finished markdown outside a reply, such as a plan to approve, drawn as a reply is.
struct ConversationMarkdownText: View {
    let markdown: String
    var linksFiles = false
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        ConversationReplyText(
            text: ConversationAttributedText(scale: scale, linksFiles: linksFiles)
                .answer(ConversationMarkdown.blocks(markdown)),
            markdown: markdown, offersCopy: false)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Parses a growing answer without reading the finished part again. Text up to a blank line
/// outside a code fence, where no list carries on, parses the same alone as in the whole.
@MainActor
final class ConversationStreamingMarkdown {
    private(set) var settled = ""
    private var settledBlocks: [ConversationMarkdownBlock] = []

    func blocks(for text: String) -> [ConversationMarkdownBlock] {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        if !text.hasPrefix(settled) {
            settled = ""
            settledBlocks = []
        }
        var tail = String(text.dropFirst(settled.count))
        let length = Self.settledLength(of: tail)
        if length > 0 {
            let part = String(tail.prefix(length))
            settled += part
            settledBlocks += ConversationMarkdown.blocks(part)
            tail = String(tail.dropFirst(length))
        }
        return settledBlocks + ConversationMarkdown.blocks(tail)
    }

    /// The characters of `text` before the last place it can be cut.
    static func settledLength(of text: String) -> Int {
        var fence: (character: Character, length: Int)?
        var offset = 0
        var afterBlank = false
        var cut = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let run = trimmed.first.map { first in (first, trimmed.prefix { $0 == first }.count) }
            if let open = fence {
                if let run, run.0 == open.character, run.1 >= open.length, run.1 == trimmed.count { fence = nil }
            } else if !trimmed.isEmpty {
                if afterBlank, line.first?.isWhitespace == false, !startsListItem(trimmed) { cut = offset }
                if let run, run.0 == "~" || run.0 == "`" && !trimmed.dropFirst(run.1).contains("`"), run.1 >= 3 { fence = (run.0, run.1) }
            }
            afterBlank = fence == nil && trimmed.isEmpty
            offset += line.count + 1
        }
        return cut
    }

    private static func startsListItem(_ line: String) -> Bool {
        // A marker still being typed may become one, so it does not count as a place to cut.
        if let first = line.first, "-*+".contains(first) { return line.dropFirst().first.map { $0 == " " } ?? true }
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty else { return false }
        return line.dropFirst(digits.count).first.map { $0 == "." || $0 == ")" } ?? true
    }
}

/// A reply's text with its Copy buttons: one under its trailing edge, one on each code block, each
/// shown while the pointer is over what it copies.
private struct ConversationReplyText: View {
    let text: NSAttributedString
    let markdown: String
    let offersCopy: Bool
    @State private var pointer: CGPoint?

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            ConversationSelectableText(text: text, source: .reply(markdown))
                #if os(macOS)
                .overlay { if offersCopy { codeButtons } }
                #endif
            #if os(macOS)
            if offersCopy {
                ConversationCopyButton(label: "Copy reply", copy: { .reply(markdown) }, isOverBlock: pointer != nil)
            }
            #endif
        }
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): pointer = location
            case .ended: pointer = nil
            }
        }
        .accessibilityAction(named: "Copy reply") { ConversationCopy.reply(markdown).write() }
    }

    private var codeButtons: some View {
        GeometryReader { geometry in
            let blocks = ConversationTextMeasure.codeBlocks(text, width: geometry.size.width)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                ConversationCopyButton(label: "Copy code", copy: { ConversationCopy(plain: block.code) },
                                       isOverBlock: pointer.map(block.frame.contains) ?? false)
                    .padding(Theme.Spacing.xs)
                    .frame(width: block.frame.width, height: block.frame.height, alignment: .topTrailing)
                    .offset(x: block.frame.minX, y: block.frame.minY)
            }
        }
    }
}
