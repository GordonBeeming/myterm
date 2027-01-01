import Foundation
import MyTermCore

/// What an opened row's detail says, worked out once and cut into pieces small enough to lay out.
struct ConversationDetailText: Equatable {
    static let previewLines = 12
    /// A few lines can still be enormous, such as minified JSON.
    static let previewBytes = 4_000
    let full: String
    let preview: String
    /// What the button that shows the rest says; nil when the preview is all of it.
    let more: String?

    init(_ result: ConversationItemDetailResult) {
        self.init([result.input.map(Self.render), result.output.map(Self.render), result.text]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n"))
    }

    init(_ text: String) {
        full = text
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)

        var shown: [Substring] = []
        var bytes = 0
        for line in lines.prefix(Self.previewLines) {
            let room = Self.previewBytes - bytes
            if line.utf8.count > room {
                if shown.isEmpty { shown.append(Self.head(line, bytes: room)) }
                break
            }
            shown.append(line)
            bytes += line.utf8.count + 1
        }
        preview = shown.joined(separator: "\n")
        if preview.utf8.count == text.utf8.count {
            more = nil
        } else if lines.count > shown.count {
            more = "Load all · \(lines.count - shown.count) more lines"
        } else {
            more = "Load all · \(text.count - preview.count) more characters"
        }
    }

    /// The start of `line`, at most `bytes` long, never splitting a character.
    private static func head(_ line: Substring, bytes: Int) -> Substring {
        var end = line.startIndex
        var size = 0
        while end < line.endIndex {
            let next = line.index(after: end)
            size += line.utf8.distance(from: end, to: next)
            if size > bytes { break }
            end = next
        }
        return line[..<end]
    }

    private static func render(_ value: ConversationJSON) -> String {
        if let string = value.stringValue { return string }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "This detail cannot be shown." }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Keeps the text of open rows, so that an event about something else does not work it out again.
@MainActor
final class ConversationDetailTexts {
    private var held: [String: (result: ConversationItemDetailResult, text: ConversationDetailText)] = [:]

    func text(for item: String, _ result: ConversationItemDetailResult) -> ConversationDetailText {
        if let known = held[item], known.result == result { return known.text }
        let text = ConversationDetailText(result)
        held[item] = (result, text)
        return text
    }

    func keep(only items: Set<String>) {
        held = held.filter { items.contains($0.key) }
    }
}
