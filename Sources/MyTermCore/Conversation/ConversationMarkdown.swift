import Foundation

/// A run of text with one style.
public struct ConversationInline: Hashable, Sendable {
    public var text: String
    public var isBold: Bool
    public var isItalic: Bool
    public var isCode: Bool
    public var link: URL?

    public init(_ text: String, isBold: Bool = false, isItalic: Bool = false, isCode: Bool = false,
                link: URL? = nil) {
        self.text = text
        self.isBold = isBold
        self.isItalic = isItalic
        self.isCode = isCode
        self.link = link
    }
}

public struct ConversationList: Hashable, Sendable {
    public struct Item: Hashable, Sendable {
        public var content: [ConversationInline]
        /// One level of nesting; anything deeper is shown at that level.
        public var children: ConversationList?

        public init(content: [ConversationInline], children: ConversationList? = nil) {
            self.content = content
            self.children = children
        }
    }

    public var isOrdered: Bool
    public var start: Int
    public var items: [Item]

    public init(isOrdered: Bool, start: Int = 1, items: [Item]) {
        self.isOrdered = isOrdered
        self.start = start
        self.items = items
    }
}

public enum ConversationMarkdownBlock: Hashable, Sendable {
    case paragraph([ConversationInline])
    case heading(level: Int, [ConversationInline])
    case list(ConversationList)
    case code(language: String?, text: String)
    case quote([ConversationMarkdownBlock])
    case rule
}

/// The subset of Markdown agents write in answers, parsed for native drawing. Text cut off
/// mid-construct, as a stream often is, still renders as far as it goes.
public enum ConversationMarkdown {
    private static let maximumQuoteDepth = 3

    public static func blocks(_ text: String) -> [ConversationMarkdownBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return blocks(lines, depth: 0)
    }

    private static func blocks(_ lines: [String], depth: Int) -> [ConversationMarkdownBlock] {
        var result: [ConversationMarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flush() {
            guard !paragraph.isEmpty else { return }
            result.append(.paragraph(inlines(paragraph.joined(separator: "\n"))))
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flush()
                index += 1
            } else if let fence = fence(trimmed) {
                flush()
                let indent = line.prefix { $0 == " " }.count
                var code: [String] = []
                index += 1
                while index < lines.count, !closes(lines[index], fence) {
                    code.append(String(lines[index].dropFirst(min(indent, lines[index].prefix { $0 == " " }.count))))
                    index += 1
                }
                index += 1
                result.append(.code(language: fence.language, text: code.joined(separator: "\n")))
            } else if let heading = heading(trimmed) {
                flush()
                result.append(.heading(level: heading.level, inlines(heading.text)))
                index += 1
            } else if isRule(trimmed) {
                flush()
                result.append(.rule)
                index += 1
            } else if trimmed.hasPrefix(">"), depth < maximumQuoteDepth {
                flush()
                var quoted: [String] = []
                while index < lines.count {
                    let next = lines[index].trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    let body = next.dropFirst()
                    quoted.append(String(body.hasPrefix(" ") ? body.dropFirst() : body))
                    index += 1
                }
                result.append(.quote(blocks(quoted, depth: depth + 1)))
            } else if marker(line) != nil {
                flush()
                result.append(.list(list(lines, &index)))
            } else {
                paragraph.append(trimmed)
                index += 1
            }
        }
        flush()
        return result
    }

    // MARK: Block shapes

    private struct Fence {
        let character: Character
        let length: Int
        let language: String?
    }

    private static func fence(_ line: String) -> Fence? {
        guard let character = line.first, character == "`" || character == "~" else { return nil }
        let length = line.prefix { $0 == character }.count
        guard length >= 3 else { return nil }
        let info = line.dropFirst(length).trimmingCharacters(in: .whitespaces)
        // Backticks after a backtick fence make it an inline code span, not a fence.
        guard character != "`" || !info.contains("`") else { return nil }
        return Fence(character: character, length: length,
                     language: info.split(separator: " ").first.map(String.init))
    }

    private static func closes(_ line: String, _ fence: Fence) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.count >= fence.length && trimmed.allSatisfy { $0 == fence.character }
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        let level = line.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let rest = line.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (min(level, 3), rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        let marks = line.filter { $0 != " " }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private struct Marker {
        let indent: Int
        let isOrdered: Bool
        let number: Int
        let text: String
    }

    private static func marker(_ line: String) -> Marker? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.count
        let rest = line.dropFirst(indent)
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        if digits.isEmpty {
            guard let bullet = rest.first, "-*+".contains(bullet), rest.dropFirst().first == " " else { return nil }
            return Marker(indent: indent, isOrdered: false, number: 1,
                          text: rest.dropFirst(2).trimmingCharacters(in: .whitespaces))
        }
        let after = rest.dropFirst(digits.count)
        guard digits.count <= 9, let number = Int(digits), let delimiter = after.first,
              delimiter == "." || delimiter == ")", after.dropFirst().first == " " else { return nil }
        return Marker(indent: indent, isOrdered: true, number: number,
                      text: after.dropFirst(2).trimmingCharacters(in: .whitespaces))
    }

    private static func list(_ lines: [String], _ index: inout Int) -> ConversationList {
        guard let first = marker(lines[index]) else { return ConversationList(isOrdered: false, items: []) }
        struct Draft {
            var text: String
            var children: [String] = []
            var childrenOrdered = false
            var childrenStart = 1
        }
        var drafts: [Draft] = []

        while index < lines.count {
            let line = lines[index]
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                // A blank line stays inside the list only if more of the same list follows.
                var next = index + 1
                while next < lines.count, lines[next].trimmingCharacters(in: .whitespaces).isEmpty { next += 1 }
                guard next < lines.count, let following = marker(lines[next]),
                      following.indent >= first.indent + 2 || following.isOrdered == first.isOrdered else { break }
                index = next
            } else if let item = marker(line), !isRule(line.trimmingCharacters(in: .whitespaces)) {
                if item.indent >= first.indent + 2, !drafts.isEmpty {
                    if drafts[drafts.count - 1].children.isEmpty {
                        drafts[drafts.count - 1].childrenOrdered = item.isOrdered
                        drafts[drafts.count - 1].childrenStart = item.number
                    }
                    drafts[drafts.count - 1].children.append(item.text)
                } else {
                    guard item.isOrdered == first.isOrdered else { break }
                    drafts.append(Draft(text: item.text))
                }
                index += 1
            } else if line.first == " " || line.first == "\t", !drafts.isEmpty,
                      fence(line.trimmingCharacters(in: .whitespaces)) == nil {
                let text = "\n" + line.trimmingCharacters(in: .whitespaces)
                if drafts[drafts.count - 1].children.isEmpty {
                    drafts[drafts.count - 1].text += text
                } else {
                    drafts[drafts.count - 1].children[drafts[drafts.count - 1].children.count - 1] += text
                }
                index += 1
            } else {
                break
            }
        }

        return ConversationList(isOrdered: first.isOrdered, start: first.number, items: drafts.map { draft in
            let children = draft.children.isEmpty ? nil : ConversationList(
                isOrdered: draft.childrenOrdered, start: draft.childrenStart,
                items: draft.children.map { ConversationList.Item(content: inlines($0)) })
            return ConversationList.Item(content: inlines(draft.text), children: children)
        })
    }

    // MARK: Inline runs

    public static func inlines(_ text: String) -> [ConversationInline] {
        var runs: [ConversationInline] = []
        parse(Array(text), style: ConversationInline(""), into: &runs)
        return runs
    }

    private static func parse(_ characters: [Character], style: ConversationInline,
                              into runs: inout [ConversationInline]) {
        var plain = ""
        var index = 0

        func emit(_ run: ConversationInline) {
            guard !run.text.isEmpty else { return }
            if var last = runs.last, last.isBold == run.isBold, last.isItalic == run.isItalic,
               last.isCode == run.isCode, last.link == run.link {
                last.text += run.text
                runs[runs.count - 1] = last
            } else {
                runs.append(run)
            }
        }

        func flush() {
            var run = style
            run.text = plain
            emit(run)
            plain = ""
        }

        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count, characters[index + 1].isPunctuation
                || characters[index + 1].isSymbol {
                plain.append(characters[index + 1])
                index += 2
            } else if character == "`", let span = codeSpan(characters, at: index) {
                flush()
                var run = style
                run.text = span.text
                run.isCode = true
                emit(run)
                index = span.end
            } else if character == "[", style.link == nil, let link = link(characters, at: index) {
                flush()
                var inner = style
                inner.link = link.url
                parse(link.label, style: inner, into: &runs)
                index = link.end
            } else if character == "*" || character == "_", let span = emphasis(characters, at: index) {
                flush()
                var inner = style
                if span.width >= 2 { inner.isBold = true }
                if span.width != 2 { inner.isItalic = true }
                parse(span.body, style: inner, into: &runs)
                index = span.end
            } else if character == "h", style.link == nil, let link = bareURL(characters, at: index) {
                flush()
                var run = style
                run.text = String(characters[index..<link.end])
                run.link = link.url
                emit(run)
                index = link.end
            } else {
                // A delimiter that opened nothing is kept whole, so `**` is not re-read as `*`.
                let width = character == "*" || character == "_" || character == "`"
                    ? runLength(characters, at: index) : 1
                plain.append(contentsOf: characters[index..<index + width])
                index += width
            }
        }
        flush()
    }

    private static func runLength(_ characters: [Character], at index: Int) -> Int {
        var end = index
        while end < characters.count, characters[end] == characters[index] { end += 1 }
        return end - index
    }

    private static func codeSpan(_ characters: [Character], at index: Int) -> (text: String, end: Int)? {
        let width = runLength(characters, at: index)
        var cursor = index + width
        while cursor < characters.count {
            guard characters[cursor] == "`" else {
                cursor += 1
                continue
            }
            let closing = runLength(characters, at: cursor)
            if closing == width {
                var body = String(characters[(index + width)..<cursor])
                if body.count > 2, body.hasPrefix(" "), body.hasSuffix(" ") {
                    body = String(body.dropFirst().dropLast())
                }
                return (body, cursor + closing)
            }
            cursor += closing
        }
        return nil
    }

    private static func emphasis(_ characters: [Character], at index: Int)
        -> (body: [Character], width: Int, end: Int)? {
        let delimiter = characters[index]
        let width = runLength(characters, at: index)
        let start = index + width
        guard width <= 3, start < characters.count, !characters[start].isWhitespace else { return nil }
        // Underscores inside a word belong to identifiers.
        if delimiter == "_", index > 0, characters[index - 1].isLetter || characters[index - 1].isNumber {
            return nil
        }
        var cursor = start
        while cursor < characters.count {
            if characters[cursor] == "`", let span = codeSpan(characters, at: cursor) {
                cursor = span.end
                continue
            }
            guard characters[cursor] == delimiter else {
                cursor += 1
                continue
            }
            let closing = runLength(characters, at: cursor)
            let end = cursor + closing
            let insideWord = delimiter == "_" && end < characters.count
                && (characters[end].isLetter || characters[end].isNumber)
            if closing == width, !characters[cursor - 1].isWhitespace, !insideWord {
                return (Array(characters[start..<cursor]), width, end)
            }
            cursor = end
        }
        return nil
    }

    private static func link(_ characters: [Character], at index: Int)
        -> (label: [Character], url: URL?, end: Int)? {
        var depth = 0
        var cursor = index
        while cursor < characters.count {
            if characters[cursor] == "[" { depth += 1 }
            if characters[cursor] == "]" {
                depth -= 1
                if depth == 0 { break }
            }
            cursor += 1
        }
        guard cursor + 1 < characters.count, characters[cursor + 1] == "(" else { return nil }
        let label = Array(characters[(index + 1)..<cursor])
        var parentheses = 0
        var end = cursor + 1
        while end < characters.count {
            if characters[end] == "(" { parentheses += 1 }
            if characters[end] == ")" {
                parentheses -= 1
                if parentheses == 0 { break }
            }
            end += 1
        }
        guard end < characters.count else { return nil }
        let target = String(characters[(cursor + 2)..<end]).trimmingCharacters(in: .whitespaces)
        // Angle brackets let a destination hold spaces.
        let destination = target.hasPrefix("<")
            ? String(target.dropFirst().prefix { $0 != ">" })
            : target.split(separator: " ").first.map(String.init) ?? ""
        // Other schemes can launch things; their label is shown without a link.
        return (label, webURL(destination) ?? fileURL(destination), end + 1)
    }

    private static func bareURL(_ characters: [Character], at index: Int) -> (url: URL, end: Int)? {
        if index > 0, characters[index - 1].isLetter || characters[index - 1].isNumber { return nil }
        let head = String(characters[index..<min(index + 8, characters.count)])
        guard head.hasPrefix("http://") || head.hasPrefix("https://") else { return nil }
        var end = index
        while end < characters.count, !characters[end].isWhitespace, !"<>\"`".contains(characters[end]) {
            end += 1
        }
        // Sentence punctuation and a wrapping bracket are not part of the address.
        while end > index {
            let last = characters[end - 1]
            let body = characters[index..<end]
            let unbalanced = (last == ")" && body.count { $0 == ")" } > body.count { $0 == "(" })
                || (last == "]" && body.count { $0 == "]" } > body.count { $0 == "[" })
            guard ".,;:!?'*_".contains(last) || unbalanced else { break }
            end -= 1
        }
        guard let url = webURL(String(characters[index..<end])) else { return nil }
        return (url, end)
    }

    /// An absolute path or `file:` URL, naming a file on the server. A line number after it is
    /// dropped, since the address is of the file. Relative paths have no folder to resolve against.
    private static func fileURL(_ destination: String) -> URL? {
        var path: String
        if destination.hasPrefix("/"), !destination.hasPrefix("//") {
            path = destination.removingPercentEncoding ?? destination
        } else if let url = URL(string: destination), url.scheme?.lowercased() == "file",
                  ["", "localhost"].contains(url.host() ?? "") {
            path = url.path(percentEncoded: false)
        } else {
            return nil
        }
        if let suffix = path.range(of: #"(#[^/]*|(:\d+){1,2})$"#, options: .regularExpression) {
            path.removeSubrange(suffix)
        }
        guard path.count > 1, path.hasPrefix("/") else { return nil }
        return URL(filePath: path, directoryHint: .notDirectory)
    }

    private static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }
}
