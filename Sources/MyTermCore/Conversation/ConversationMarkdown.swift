import Foundation

/// A run of text with one style.
public struct ConversationInline: Hashable, Sendable {
    public var text: String
    public var isBold: Bool
    public var isItalic: Bool
    public var isCode: Bool
    public var isStruck: Bool
    public var link: URL?

    public init(_ text: String, isBold: Bool = false, isItalic: Bool = false, isCode: Bool = false,
                isStruck: Bool = false, link: URL? = nil) {
        self.text = text
        self.isBold = isBold
        self.isItalic = isItalic
        self.isCode = isCode
        self.isStruck = isStruck
        self.link = link
    }
}

public struct ConversationList: Hashable, Sendable {
    public struct Item: Hashable, Sendable {
        public var content: [ConversationInline]
        /// Set for a task: whether its box is ticked.
        public var isDone: Bool?
        /// One level of nesting; anything deeper is shown at that level.
        public var children: ConversationList?

        public init(content: [ConversationInline], isDone: Bool? = nil, children: ConversationList? = nil) {
            self.content = content
            self.isDone = isDone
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

public struct ConversationTable: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable { case natural, left, center, right }

    /// One per column.
    public var alignments: [Alignment]
    public var header: [[ConversationInline]]
    /// Each with a cell for every column.
    public var rows: [[[ConversationInline]]]

    public init(alignments: [Alignment], header: [[ConversationInline]], rows: [[[ConversationInline]]]) {
        self.alignments = alignments
        self.header = header
        self.rows = rows
    }
}

public enum ConversationMarkdownBlock: Hashable, Sendable {
    case paragraph([ConversationInline])
    case heading(level: Int, [ConversationInline])
    case list(ConversationList)
    case code(language: String?, text: String)
    case quote([ConversationMarkdownBlock])
    case table(ConversationTable)
    case rule
}

/// The subset of Markdown agents write in answers, parsed for native drawing. Text cut off
/// mid-construct, as a stream often is, still renders as far as it goes.
public enum ConversationMarkdown {
    private static let maximumQuoteDepth = 3
    /// Every row gets a cell for each column, so a wide header over short rows would cost far more
    /// than its text.
    private static let maximumColumns = 50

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
            } else if let alignments = tableColumns(lines, at: index) {
                flush()
                result.append(.table(table(lines, &index, alignments: alignments)))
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
                      fence(line.trimmingCharacters(in: .whitespaces)) == nil, tableColumns(lines, at: index) == nil {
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
                items: draft.children.map { item($0) })
            return item(draft.text, children: children)
        })
    }

    private static func item(_ text: String, children: ConversationList? = nil) -> ConversationList.Item {
        let box = text.prefix(3).lowercased()
        guard box == "[ ]" || box == "[x]", let space = text.dropFirst(3).first,
              space == " " || space == "\t" else {
            return ConversationList.Item(content: inlines(text), children: children)
        }
        return ConversationList.Item(content: inlines(text.dropFirst(4).trimmingCharacters(in: .whitespaces)), isDone: box == "[x]",
                                     children: children)
    }

    // MARK: Tables

    /// The columns of the table whose header is at `index`, if one starts there: a header row needs
    /// a delimiter row under it with as many cells.
    private static func tableColumns(_ lines: [String], at index: Int) -> [ConversationTable.Alignment]? {
        guard index + 1 < lines.count, lines[index].contains("|"), lines[index + 1].contains("|"),
              lines[index + 1].allSatisfy({ "|-: \t".contains($0) }), let header = cells(lines[index]),
              let delimiters = cells(lines[index + 1]), delimiters.count == header.count,
              header.count <= maximumColumns else { return nil }
        var alignments: [ConversationTable.Alignment] = []
        for cell in delimiters {
            let dashes = cell.drop { $0 == ":" }.prefix { $0 == "-" }.count
            let left = cell.hasPrefix(":")
            let right = cell.hasSuffix(":") && cell.count > 1
            guard dashes > 0, cell.count == dashes + (left ? 1 : 0) + (right ? 1 : 0) else { return nil }
            alignments.append(left && right ? .center : left ? .left : right ? .right : .natural)
        }
        return alignments
    }

    private static func table(_ lines: [String], _ index: inout Int,
                              alignments: [ConversationTable.Alignment]) -> ConversationTable {
        let header = (cells(lines[index]) ?? []).map(cell)
        var rows: [[[ConversationInline]]] = []
        index += 2
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard var row = cells(line), fence(trimmed) == nil, heading(trimmed) == nil, !trimmed.hasPrefix(">"),
                  marker(line) == nil else { break }
            if row.count > alignments.count {
                // Usually a pipe that should have been escaped, so the words are kept.
                let last = alignments.count - 1
                row = row[..<last] + [row[last...].joined(separator: " | ")]
            }
            row += Array(repeating: "", count: alignments.count - row.count)
            rows.append(row.map(cell))
            index += 1
        }
        return ConversationTable(alignments: alignments, header: header, rows: rows)
    }

    /// A row's cells, or nothing for a line without a pipe between or around them. A pipe that is
    /// escaped or inside a code span belongs to its cell.
    private static func cells(_ line: String) -> [String]? {
        let characters = Array(line.trimmingCharacters(in: .whitespaces))
        var cells: [String] = []
        var cell = ""
        var hasPipe = false
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\\", index + 1 < characters.count {
                cell += String(characters[index...index + 1])
                index += 2
            } else if character == "`" {
                let end = codeSpan(characters, at: index)?.end ?? index + runLength(characters, at: index)
                cell += String(characters[index..<end])
                index = end
            } else if character == "|" {
                hasPipe = true
                if index > 0 { cells.append(cell) }
                cell = ""
                index += 1
            } else {
                cell.append(character)
                index += 1
            }
        }
        // Empty only after a closing pipe, which no cell follows.
        if !cell.isEmpty { cells.append(cell) }
        guard hasPipe, !cells.isEmpty else { return nil }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func cell(_ text: String) -> [ConversationInline] {
        inlines(text, inTableCell: true).map { run in
            var run = run
            if !run.isCode {
                // The only way to break a line in a cell.
                run.text = run.text.replacingOccurrences(of: #"\s*<br\s*/?>\s*"#, with: "\n",
                                                         options: [.regularExpression, .caseInsensitive])
            }
            return run
        }
    }

    // MARK: Inline runs

    public static func inlines(_ text: String) -> [ConversationInline] {
        inlines(text, inTableCell: false)
    }

    private static func inlines(_ text: String, inTableCell: Bool) -> [ConversationInline] {
        var runs: [ConversationInline] = []
        parse(Array(text), style: ConversationInline(""), inTableCell: inTableCell, into: &runs)
        return runs
    }

    /// Enough for a picture inside a link. Labels nested deeper are shown as written, because each
    /// level is another call and an answer can hold enough of them to run out of stack.
    private static let deepestLabel = 2

    private static func isEscape(_ characters: [Character], at index: Int) -> Bool {
        guard characters[index] == "\\", index + 1 < characters.count else { return false }
        let next = characters[index + 1]
        return next.isPunctuation || next.isSymbol
    }

    /// `labels` counts the link and picture labels these characters are inside.
    private static func parse(_ characters: [Character], style: ConversationInline, labels: Int = 0,
                              inTableCell: Bool, into runs: inout [ConversationInline]) {
        var plain = ""
        var index = 0

        func emit(_ run: ConversationInline) {
            guard !run.text.isEmpty else { return }
            if var last = runs.last, last.isBold == run.isBold, last.isItalic == run.isItalic,
               last.isCode == run.isCode, last.isStruck == run.isStruck, last.link == run.link {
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
            if isEscape(characters, at: index) {
                plain.append(characters[index + 1])
                index += 2
            } else if character == "`", let span = codeSpan(characters, at: index) {
                flush()
                var run = style
                // Code keeps its backslashes except the escape used for a table pipe.
                run.text = inTableCell ? span.text.replacingOccurrences(of: "\\|", with: "|") : span.text
                run.isCode = true
                if labels == 0 { run.link = automaticLink(run.text, literalPath: true) }
                emit(run)
                index = span.end
            } else if character == "[", style.link == nil, labels < deepestLabel,
                      let link = link(characters, at: index) {
                flush()
                var inner = style
                inner.link = link.url
                parse(link.label, style: inner, labels: labels + 1, inTableCell: inTableCell, into: &runs)
                index = link.end
            } else if character == "!", labels < deepestLabel, index + 1 < characters.count,
                      characters[index + 1] == "[", let image = link(characters, at: index + 1) {
                // A picture is offered as a link to it, named by its description, unless it is
                // itself the label of a link.
                flush()
                var inner = style
                inner.link = style.link ?? image.url
                parse(image.label.isEmpty ? Array("Image") : image.label, style: inner, labels: labels + 1,
                      inTableCell: inTableCell, into: &runs)
                index = image.end
            } else if character == "~", !style.isStruck, runLength(characters, at: index) == 2,
                      let span = emphasis(characters, at: index) {
                flush()
                var inner = style
                inner.isStruck = true
                parse(span.body, style: inner, labels: labels, inTableCell: inTableCell, into: &runs)
                index = span.end
            } else if character == "*" || character == "_", let span = emphasis(characters, at: index) {
                flush()
                var inner = style
                if span.width >= 2 { inner.isBold = true }
                if span.width != 2 { inner.isItalic = true }
                parse(span.body, style: inner, labels: labels, inTableCell: inTableCell, into: &runs)
                index = span.end
            } else if labels == 0, let link = bareURL(characters, at: index) {
                flush()
                var run = style
                run.text = link.text
                run.link = link.url
                emit(run)
                index = link.end
            } else {
                // A delimiter that opened nothing is kept whole, so `**` is not re-read as `*`.
                let width = character == "*" || character == "_" || character == "`" || character == "~"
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
            if characters[cursor] == "\\" {
                cursor += 2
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

    private static func automaticLink(_ text: String, literalPath: Bool = false) -> URL? {
        if text.hasPrefix("/") {
            // Arguments to a slash command can themselves contain paths or version numbers.
            let firstWord = text.dropFirst().prefix { !$0.isWhitespace }
            guard firstWord.contains("/") || firstWord.contains(".") else { return nil }
            return fileURL(text, literalPath: literalPath)
        }
        guard !text.contains(where: \.isWhitespace) else { return nil }
        if text.hasPrefix("file://") { return fileURL(text) }
        if text.hasPrefix("https://") || text.hasPrefix("http://") { return webURL(text) }
        return nil
    }

    private static func bareURL(_ characters: [Character], at index: Int)
        -> (text: String, url: URL, end: Int)? {
        let first = characters[index]
        guard first == "/" || first == "f" || first == "h" else { return nil }
        if first == "/", index + 1 < characters.count, characters[index + 1] == "/" { return nil }
        if index > 0 {
            let previous = characters[index - 1]
            if first == "/" {
                guard previous.isWhitespace || "([{<\"'“‘".contains(previous) else { return nil }
            } else if previous.isLetter || previous.isNumber {
                return nil
            }
        }
        if first != "/" {
            let head = String(characters[index..<min(index + 8, characters.count)])
            guard head.hasPrefix("http://") || head.hasPrefix("https://") || head.hasPrefix("file://") else { return nil }
        }
        var end = index
        var text: [Character] = []
        var lastEscapedEnd = index
        var parentheses = 0, brackets = 0, braces = 0
        let wrappers: [Character: Character] = ["(": ")", "[": "]", "{": "}", "<": ">", "\"": "\"",
                                                 "'": "'", "*": "*", "`": "`", "“": "”", "‘": "’"]
        let wrapper = index > 0 ? wrappers[characters[index - 1]] : nil
        while end < characters.count, !characters[end].isWhitespace, !"<>\"`".contains(characters[end]) {
            let escaped = isEscape(characters, at: end)
            let character = characters[escaped ? end + 1 : end]
            switch character {
            case "(": parentheses += 1
            case ")": parentheses -= 1
            case "[": brackets += 1
            case "]": brackets -= 1
            case "{": braces += 1
            case "}": braces -= 1
            default: break
            }
            text.append(character)
            end += escaped ? 2 : 1
            if escaped { lastEscapedEnd = end }
        }
        let punctuation = first == "h" ? ".,;:!?'*_”’" : ".,;:!?'*”’"
        // Sentence punctuation and a wrapping bracket are not part of the address.
        while end > lastEscapedEnd {
            let last = characters[end - 1]
            if last == ")", parentheses < 0 { parentheses += 1 }
            else if last == "]", brackets < 0 { brackets += 1 }
            else if last == "}", braces < 0 { braces += 1 }
            else if !punctuation.contains(last) { break }
            end -= 1
            text.removeLast()
        }
        if end == lastEscapedEnd, let wrapper, text.last == wrapper,
           (wrapper != ")" || parentheses < 0),
           (wrapper != "]" || brackets < 0),
           (wrapper != "}" || braces < 0) {
            end -= 2
            text.removeLast()
        }
        let reference = String(text)
        guard let url = automaticLink(reference) else { return nil }
        return (reference, url, end)
    }

    /// An absolute path or `file:` URL, naming a file on the server. A line number after it is
    /// dropped, since the address is of the file. Relative paths have no folder to resolve against.
    private static func fileURL(_ destination: String, literalPath: Bool = false) -> URL? {
        var path: String
        if destination.hasPrefix("/"), !destination.hasPrefix("//") {
            path = literalPath ? destination : destination.removingPercentEncoding ?? destination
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
