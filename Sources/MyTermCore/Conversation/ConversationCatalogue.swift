import Foundation

// MARK: - Catalogue

public enum ConversationCatalogueState: ConversationStringValue {
    case ready
    /// The server is still asking the agent; ask again.
    case loading
    case unavailable
    case other(String)

    public init(_ value: String) {
        switch value {
        case "ready": self = .ready
        case "loading": self = .loading
        case "unavailable": self = .unavailable
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .ready: "ready"
        case .loading: "loading"
        case .unavailable: "unavailable"
        case .other(let value): value
        }
    }
}

public enum ConversationTriggerMode: ConversationStringValue {
    case list
    /// Nothing to list. Not spelled `none`, which would read as a missing value.
    case unlisted
    case other(String)

    public init(_ value: String) {
        switch value {
        case "list": self = .list
        case "none": self = .unlisted
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .list: "list"
        case .unlisted: "none"
        case .other(let value): value
        }
    }
}

public enum ConversationCatalogueEntryKind: ConversationStringValue {
    case command, skill
    case other(String)

    public init(_ value: String) {
        switch value {
        case "command": self = .command
        case "skill": self = .skill
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .command: "command"
        case .skill: "skill"
        case .other(let value): value
        }
    }
}

public enum ConversationCatalogueSource: ConversationStringValue {
    case builtin, project, user, plugin
    case other(String)

    public init(_ value: String) {
        switch value {
        case "builtin": self = .builtin
        case "project": self = .project
        case "user": self = .user
        case "plugin": self = .plugin
        default: self = .other(value)
        }
    }

    public var value: String {
        switch self {
        case .builtin: "builtin"
        case .project: "project"
        case .user: "user"
        case .plugin: "plugin"
        case .other(let value): value
        }
    }
}

/// A command or skill that can be named in a message.
public struct ConversationCatalogueEntry: Codable, Hashable, Sendable, Identifiable {
    /// Without the trigger character.
    public var name: String
    public var trigger: String
    public var kind: ConversationCatalogueEntryKind
    public var description: String
    public var argumentHint: String?
    public var source: ConversationCatalogueSource
    public var plugin: String?
    public var aliases: [String]
    public var path: String?
    public var enabled: Bool

    /// Two skills can share a name, so where each came from is part of its identity.
    public var id: String { "\(invocation)\u{0}\(path ?? plugin ?? source.value)" }

    /// The name as it is typed.
    public var invocation: String { trigger + name }

    /// Agents send these with HTML entities escaped. They are shown as plain text, never as markup.
    public var displayDescription: String { description.decodingHTMLEntities }
    public var displayArgumentHint: String? { argumentHint?.decodingHTMLEntities }

    public init(name: String, trigger: String, kind: ConversationCatalogueEntryKind, description: String = "",
                argumentHint: String? = nil, source: ConversationCatalogueSource, plugin: String? = nil,
                aliases: [String] = [], path: String? = nil, enabled: Bool = true) {
        self.name = name
        self.trigger = trigger
        self.kind = kind
        self.description = description
        self.argumentHint = argumentHint
        self.source = source
        self.plugin = plugin
        self.aliases = aliases
        self.path = path
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case name, trigger, kind, description, argumentHint, source, plugin, aliases, path, enabled
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            name: try container.decode(String.self, forKey: .name),
            trigger: try container.decode(String.self, forKey: .trigger),
            kind: try container.decode(ConversationCatalogueEntryKind.self, forKey: .kind),
            description: try container.decodeIfPresent(String.self, forKey: .description) ?? "",
            argumentHint: try container.decodeIfPresent(String.self, forKey: .argumentHint),
            source: try container.decodeIfPresent(ConversationCatalogueSource.self, forKey: .source) ?? .other(""),
            plugin: try container.decodeIfPresent(String.self, forKey: .plugin),
            aliases: try container.decodeIfPresent([String].self, forKey: .aliases) ?? [],
            path: try container.decodeIfPresent(String.self, forKey: .path),
            enabled: try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true)
    }
}

/// What one agent, in one folder, can be asked for by name.
public struct ConversationCatalogue: Codable, Hashable, Sendable {
    public var agent: ConversationAgent
    public var state: ConversationCatalogueState
    /// Why there is no list, in words for a person.
    public var message: String?
    public var triggers: [String: ConversationTriggerMode]
    /// What to say under a trigger that lists nothing.
    public var notes: [String: String]
    /// How many the agent has, which can be more than were sent.
    public var total: Int
    public var entries: [ConversationCatalogueEntry]

    public init(agent: ConversationAgent, state: ConversationCatalogueState, message: String? = nil,
                triggers: [String: ConversationTriggerMode] = [:], notes: [String: String] = [:],
                total: Int? = nil, entries: [ConversationCatalogueEntry] = []) {
        self.agent = agent
        self.state = state
        self.message = message
        self.triggers = triggers
        self.notes = notes
        self.total = total ?? entries.count
        self.entries = entries
    }

    private enum CodingKeys: String, CodingKey {
        case agent, state, message, triggers, notes, total, entries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            agent: try container.decode(ConversationAgent.self, forKey: .agent),
            state: try container.decode(ConversationCatalogueState.self, forKey: .state),
            message: try container.decodeIfPresent(String.self, forKey: .message),
            triggers: try container.decodeIfPresent([String: ConversationTriggerMode].self, forKey: .triggers) ?? [:],
            notes: try container.decodeIfPresent([String: String].self, forKey: .notes) ?? [:],
            total: try container.decodeIfPresent(Int.self, forKey: .total),
            entries: try container.decodeIfPresent([ConversationCatalogueEntry].self, forKey: .entries) ?? [])
    }

    /// The trigger `/` stands in for when one character is to reach skills in every agent: only
    /// where `/` lists nothing and another trigger does. `unifiedTrigger` is the person's setting.
    public func triggerBehindSlash(unifiedTrigger: Bool) -> String? {
        guard unifiedTrigger, triggers["/"] == .unlisted else { return nil }
        return triggers.filter { $0.key != "/" && $0.value == .list }.keys.sorted().first
    }

    /// The entry a message starts by naming, by its name or an alias. A `/` standing in for another
    /// trigger takes the name only, as that is all `translatingForAgent` rewrites.
    public func entry(startingMessage text: String, unifiedTrigger: Bool = false) -> ConversationCatalogueEntry? {
        guard let token = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        if token.hasPrefix("/"), let other = triggerBehindSlash(unifiedTrigger: unifiedTrigger) {
            return entries.first { $0.trigger == other && $0.name == token.dropFirst() }
        }
        return entries.first { entry in
            ([entry.name] + entry.aliases).contains { entry.trigger + $0 == token }
        }
    }

    /// What the command the message starts with takes, to show while its arguments are typed.
    public func argumentHint(for text: String, unifiedTrigger: Bool = false) -> String? {
        entry(startingMessage: text, unifiedTrigger: unifiedTrigger)?.displayArgumentHint
    }

    /// What to send for what was typed: a `/name` standing in for another trigger gets the agent's
    /// own. Only a whole word naming an enabled entry exactly, outside code, is rewritten.
    public func translatingForAgent(_ text: String, unifiedTrigger: Bool) -> String {
        guard let other = triggerBehindSlash(unifiedTrigger: unifiedTrigger) else { return text }
        let names = Set(entries.filter { $0.trigger == other && $0.enabled }.map(\.name))
        let scalars = Array(text.unicodeScalars)
        let code = Self.codePositions(scalars)
        var result = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let startsWord = index == 0 || scalars[index - 1].properties.isWhitespace
            if scalar == "/", startsWord, !code[index] {
                var word = String.UnicodeScalarView()
                word.append(contentsOf: scalars[(index + 1)...].prefix { !$0.properties.isWhitespace })
                if names.contains(String(word)) {
                    result.append(contentsOf: other.unicodeScalars)
                    continue
                }
            }
            result.append(scalar)
        }
        return String(result)
    }

    /// Which positions Markdown reads as code: fenced blocks and indented blocks, also inside quotes
    /// and lists, and inline spans within a paragraph. `ConversationMarkdown` draws a subset and
    /// keeps no positions, so it cannot answer this.
    private static func codePositions(_ text: [Unicode.Scalar]) -> [Bool] {
        var code = [Bool](repeating: false, count: text.count)
        var fence: (mark: Unicode.Scalar, length: Int, quotes: Int, column: Int, indent: Int)?
        var paragraph: Range<Int>?
        var paragraphQuotes = 0
        /// Where the enclosing list item's text starts; code inside it is indented from there.
        var listColumn = 0
        /// The list indent a quote sits at when it is inside an item, so its later lines are found.
        var quoteIndent = 0

        func endParagraph() {
            defer { paragraph = nil }
            guard let span = paragraph else { return }
            var runs: [Range<Int>] = []
            var index = span.lowerBound
            while index < span.upperBound {
                guard text[index] == "`" else { index += 1; continue }
                let start = index
                while index < span.upperBound, text[index] == "`" { index += 1 }
                runs.append(start..<index)
            }
            var next = 0
            while next < runs.count {
                var opening = runs[next]
                // An escaped backtick is a literal one and opens nothing. Only openers are checked:
                // inside a span a backslash is just a backslash.
                var backslashes = 0
                while opening.lowerBound - backslashes > span.lowerBound,
                      text[opening.lowerBound - backslashes - 1] == "\\" {
                    backslashes += 1
                }
                if backslashes % 2 == 1 { opening = opening.dropFirst() }
                if !opening.isEmpty, let closing = runs[(next + 1)...].firstIndex(where: { $0.count == opening.count }) {
                    for position in opening.lowerBound..<runs[closing].upperBound { code[position] = true }
                    next = closing + 1
                } else {
                    next += 1
                }
            }
        }

        var start = 0
        while start < text.count {
            let end = text[start...].firstIndex(of: "\n").map { $0 + 1 } ?? text.count
            defer { start = end }
            var line = MarkdownLine(text[start..<end])
            var quotes = 0
            let indent = fence?.indent ?? max(quoteIndent, listColumn)
            while quotes < (fence?.quotes ?? .max), line.takeQuoteMarker(within: indent) { quotes += 1 }

            if let open = fence {
                // Leaving the quote ends the fence with it.
                if quotes == open.quotes {
                    for position in start..<end { code[position] = true }
                    let length = line.rest.prefix { $0 == open.mark }.count
                    if length >= open.length, line.column <= open.column + 3,
                       line.rest.dropFirst(length).allSatisfy(\.properties.isWhitespace) {
                        fence = nil
                    }
                    continue
                }
                fence = nil
                while line.takeQuoteMarker(within: indent) { quotes += 1 }
            }
            if quotes == 0, !line.isBlank, line.column < quoteIndent { quoteIndent = 0 }

            if quotes != paragraphQuotes {
                endParagraph()
                listColumn = 0
                paragraphQuotes = quotes
            }
            guard !line.isBlank else {
                endParagraph()
                continue
            }
            var base = line.column >= listColumn ? listColumn : 0
            // Before the list markers, since `* * *` also reads as one.
            if line.isRule, line.column - base < 4 || paragraph != nil {
                endParagraph()
                if line.column == 0 { listColumn = 0 }
                continue
            }
            var startsItem = false
            // Lists and quotes can hold each other on one line, in either order.
            while line.column - base < 4, let column = line.takeListMarker() {
                base = column
                startsItem = true
                guard line.takeQuoteMarker(within: base) else { continue }
                endParagraph()
                quoteIndent = base
                repeat { quotes += 1 } while line.takeQuoteMarker(within: 0)
                paragraphQuotes = quotes
                listColumn = 0
                base = 0
                startsItem = false
            }
            if startsItem {
                endParagraph()
                listColumn = base
            } else if line.column == 0, listColumn > 0 {
                // The renderer carries an item on to indented lines only.
                endParagraph()
                listColumn = 0
            } else if base == 0, paragraph == nil {
                listColumn = 0
            }

            // In a paragraph, the renderer starts a block however far in its line is indented.
            let continuing = paragraph != nil
            if let mark = line.rest.first, mark == "`" || mark == "~" {
                let length = line.rest.prefix { $0 == mark }.count
                if length >= 3, mark == "~" || !line.rest.dropFirst(length).contains("`") {
                    endParagraph()
                    fence = (mark, length, quotes, line.column, quoteIndent)
                    for position in start..<end { code[position] = true }
                    continue
                }
            }
            // A heading is one line, and its backticks pair only with each other.
            if line.isHeading, line.column - base < 4 || continuing {
                endParagraph()
                paragraph = start..<end
                endParagraph()
                continue
            }
            if line.column - base >= 4 {
                // An indented line otherwise carries a paragraph on rather than starting code.
                if !continuing {
                    for position in start..<end { code[position] = true }
                    continue
                }
                if line.isQuote || line.isListItem { endParagraph() }
            }
            if line.isBlank {
                endParagraph()
            } else {
                paragraph = (paragraph?.lowerBound ?? start)..<end
            }
        }
        endParagraph()
        return code
    }
}

/// One line with its quote and list markers taken off from the front.
private struct MarkdownLine {
    private(set) var rest: ArraySlice<Unicode.Scalar>
    /// How far in `rest` starts, counting a tab to the next multiple of four.
    private(set) var column = 0

    init(_ line: ArraySlice<Unicode.Scalar>) {
        rest = line
        skipSpace()
    }

    var isBlank: Bool { rest.allSatisfy(\.properties.isWhitespace) }

    // The next four match what `ConversationMarkdown` takes to start a block.

    var isHeading: Bool {
        let level = rest.prefix { $0 == "#" }.count
        let after = rest.dropFirst(level)
        return (1...6).contains(level) && after.first == " " && !after.allSatisfy(\.properties.isWhitespace)
    }

    /// A thematic break: three or more of one of `-`, `*` or `_`, and nothing else but space.
    var isRule: Bool {
        let marks = rest.filter { !$0.properties.isWhitespace }
        guard marks.count >= 3, let first = marks.first, first == "-" || first == "*" || first == "_"
        else { return false }
        return marks.allSatisfy { $0 == first }
    }

    var isQuote: Bool { rest.first == ">" }

    var isListItem: Bool {
        var line = self
        return line.takeListMarker() != nil
    }

    private mutating func skipSpace() {
        while let first = rest.first, first == " " || first == "\t" {
            column = first == "\t" ? (column / 4 + 1) * 4 : column + 1
            rest = rest.dropFirst()
        }
    }

    /// `indent` is where the enclosing list item's text starts; four past it is code.
    mutating func takeQuoteMarker(within indent: Int) -> Bool {
        guard rest.first == ">", column < indent + 4 else { return false }
        rest = rest.dropFirst()
        // One space belongs to the marker; indentation inside the quote is counted from after it.
        if rest.first == " " { rest = rest.dropFirst() }
        column = 0
        skipSpace()
        return true
    }

    /// The column the item's text starts at, or nil when the line does not start an item.
    mutating func takeListMarker() -> Int? {
        let digits = rest.prefix { $0 >= "0" && $0 <= "9" }.count
        let delimiters: [Unicode.Scalar] = digits == 0 ? ["-", "*", "+"] : [".", ")"]
        let after = rest.dropFirst(digits)
        guard digits <= 9, let delimiter = after.first, delimiters.contains(delimiter),
              let space = after.dropFirst().first, space == " " || space == "\t" else { return nil }
        let marked = column + digits + 1
        rest = after.dropFirst()
        column = marked
        skipSpace()
        // Five or more spaces after the marker leave the rest indented as code.
        return column - marked > 4 ? marked + 1 : column
    }
}

// MARK: - Entities

public extension String {
    /// The text with the basic HTML entities turned back into characters, in one pass: what that
    /// pass produces is not read again, and anything unrecognised stays as written.
    var decodingHTMLEntities: String {
        guard contains("&") else { return self }
        var result = ""
        var rest = self[...]
        while let ampersand = rest.firstIndex(of: "&") {
            result += rest[..<ampersand]
            rest = rest[ampersand...].dropFirst()
            // The longest one understood is `#x10FFFF`.
            if let semicolon = rest.prefix(9).firstIndex(of: ";"),
               let decoded = Self.character(forEntity: rest[..<semicolon]) {
                result.append(decoded)
                rest = rest[rest.index(after: semicolon)...]
            } else {
                result += "&"
            }
        }
        result += rest
        return result
    }

    private static func character(forEntity name: Substring) -> Character? {
        switch name {
        case "lt": return "<"
        case "gt": return ">"
        case "amp": return "&"
        case "quot": return "\""
        case "apos": return "'"
        default: break
        }
        guard name.first == "#" else { return nil }
        var digits = name.dropFirst()
        var radix = 10
        if digits.first == "x" || digits.first == "X" {
            digits = digits.dropFirst()
            radix = 16
        }
        // `UInt32` would also take a leading sign.
        guard digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: radix), value != 0
        else { return nil }
        return Unicode.Scalar(value).map(Character.init)
    }
}

// MARK: - Completion

/// The command or skill being typed at the caret. All offsets count UTF-16 units, as text views do.
public struct ConversationCommandQuery: Hashable, Sendable {
    public var text: String
    public var trigger: String
    /// What has been typed after the trigger, up to the caret.
    public var query: String
    /// The whole token, trigger included, which choosing an entry replaces.
    public var range: Range<Int>
    /// Set when this trigger lists nothing and there is something to say about why.
    public var note: String?
    /// The trigger whose entries are offered, which differs from `trigger` when `/` stands in for it.
    private var listedTrigger: String

    public var nsRange: NSRange { NSRange(location: range.lowerBound, length: range.count) }

    /// Nil unless the caret is in a token that starts the message or follows whitespace, and begins
    /// with a trigger this catalogue lists or explains. With `unifiedTrigger`, `/` also reaches the
    /// entries of the trigger it stands in for.
    public init?(text: String, caret: Int, catalogue: ConversationCatalogue, unifiedTrigger: Bool = false) {
        let units = Array(text.utf16)
        guard caret > 0, caret <= units.count else { return nil }
        var start = caret
        while start > 0, !Self.isSpace(units[start - 1]) { start -= 1 }
        var end = caret
        while end < units.count, !Self.isSpace(units[end]) { end += 1 }
        guard start < caret else { return nil }
        let trigger = String(decoding: units[start..<start + 1], as: UTF16.self)
        let borrowed = trigger == "/" ? catalogue.triggerBehindSlash(unifiedTrigger: unifiedTrigger) : nil
        let listed = catalogue.triggers[trigger] == .list || borrowed != nil
        let note = listed ? nil : catalogue.notes[trigger]
        guard listed || (catalogue.triggers[trigger] != nil && note != nil) else { return nil }
        // A second slash makes it a path, not a command.
        guard !units[(start + 1)..<end].contains(UInt16(UInt8(ascii: "/"))) else { return nil }
        self.text = text
        self.trigger = trigger
        self.query = String(decoding: units[(start + 1)..<caret], as: UTF16.self)
        self.range = start..<end
        self.note = note
        self.listedTrigger = borrowed ?? trigger
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        Unicode.Scalar(unit)?.properties.isWhitespace ?? false
    }

    /// Best first: the name starts with what was typed, then a word in it does, then it appears
    /// anywhere in the name, then in the description. Disabled entries come after all the others.
    public func matches(in catalogue: ConversationCatalogue, limit: Int = .max) -> [ConversationCatalogueEntry] {
        let wanted = query.lowercased()
        let ranked = catalogue.entries.compactMap { entry -> (entry: ConversationCatalogueEntry, rank: Int)? in
            guard entry.trigger == listedTrigger, let rank = Self.rank(entry, wanted) else { return nil }
            // Offered under the character the person typed.
            var shown = entry
            shown.trigger = trigger
            return (shown, rank)
        }
        return ranked.sorted { left, right in
            if left.entry.enabled != right.entry.enabled { return left.entry.enabled }
            if left.rank != right.rank { return left.rank < right.rank }
            return left.entry.name.lowercased() < right.entry.name.lowercased()
        }
        .prefix(max(0, limit)).map(\.entry)
    }

    private static func rank(_ entry: ConversationCatalogueEntry, _ wanted: String) -> Int? {
        if wanted.isEmpty { return 0 }
        let names = ([entry.name] + entry.aliases).map { $0.lowercased() }
        if names.contains(where: { $0.hasPrefix(wanted) }) { return 0 }
        if names.contains(where: { name in
            name.indices.contains { index in
                (name[index] == ":" || name[index] == "-") && name[name.index(after: index)...].hasPrefix(wanted)
            }
        }) { return 1 }
        if names.contains(where: { $0.contains(wanted) }) { return 2 }
        return entry.displayDescription.lowercased().contains(wanted) ? 3 : nil
    }

    /// The text with the token replaced by this entry and one space after it, and where the caret goes.
    public func inserting(_ entry: ConversationCatalogueEntry) -> (text: String, caret: Int) {
        let units = Array(text.utf16)
        let name = Array((trigger + entry.name).utf16)
        var rest = units[range.upperBound...]
        if rest.first == UInt16(UInt8(ascii: " ")) { rest = rest.dropFirst() }
        let joined = Array(units[..<range.lowerBound]) + name + [UInt16(UInt8(ascii: " "))] + Array(rest)
        return (String(decoding: joined, as: UTF16.self), range.lowerBound + name.count + 1)
    }
}
