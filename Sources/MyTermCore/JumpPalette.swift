import Foundation

/// The agent states a person can filter the jump palette by. `.exited` has no token because a
/// pane that is back at its shell has nothing to jump to an agent for.
public enum JumpPaletteStateToken: String, CaseIterable, Sendable {
    case working
    case reply
    case finished
    case idle

    /// What the palette shows people for this state.
    public var label: String {
        switch self {
        case .working: "Working"
        case .reply: "Needs reply"
        case .finished: "Finished"
        case .idle: "Idle"
        }
    }

    public var activity: AgentActivity {
        switch self {
        case .working: .working
        case .reply: .awaitingInput
        case .finished: .finished
        case .idle: .ready
        }
    }

    /// The word as typed in the query, such as `$working`.
    public var token: String { "$" + rawValue }

    /// Nil for no activity and for `.exited`, which no token selects.
    public init?(activity: AgentActivity?) {
        guard let activity else { return nil }
        guard let match = Self.allCases.first(where: { $0.activity == activity }) else { return nil }
        self = match
    }
}

/// What the person typed into the jump palette, split into the parts that select a mode, filter
/// by agent state, or narrow by text.
public struct JumpPaletteQuery: Equatable, Sendable {
    public enum Mode: Sendable {
        /// Find folders, workspaces and tabs by name.
        case jump
        /// Find text inside terminal output and browser pages. Entered with a leading `!`.
        case contents
    }

    public let mode: Mode
    /// Plain words, all of which must match.
    public let words: [String]
    /// Completed state tokens, in the order typed and without repeats. Several mean "any of".
    public let states: [JumpPaletteStateToken]
    /// The text after `$` of a state word still being typed, or "" for a bare `$`. It filters
    /// nothing; the palette offers the states it could become instead.
    public let pendingStateToken: String?

    public var isEmpty: Bool {
        words.isEmpty && states.isEmpty && pendingStateToken == nil
    }

    public init(parsing text: String) {
        var body = Substring(text)
        if let first = body.firstIndex(where: { !$0.isWhitespace }), body[first] == "!" {
            mode = .contents
            body = body[body.index(after: first)...]
        } else {
            mode = .jump
        }

        var rawWords = body.split(whereSeparator: \.isWhitespace).map(String.init)
        // A word is only still being typed while nothing follows it. One that already spells a
        // whole state is applied at once: no one should have to type a space to finish `$idle`.
        var pending: String?
        if let last = rawWords.last, last.hasPrefix("$"), let end = text.last, !end.isWhitespace {
            let typed = String(last.dropFirst())
            // Only a word that could still become a state is pending; `$HOME` never can.
            if JumpPaletteStateToken(rawValue: typed.lowercased()) == nil,
               !Self.states(matchingPrefix: typed).isEmpty {
                pending = typed
                rawWords.removeLast()
            }
        }

        var words: [String] = []
        var states: [JumpPaletteStateToken] = []
        for word in rawWords {
            // A `$` word naming no state is text like any other, so `!echo $HOME` can search for it.
            guard word.hasPrefix("$"), let state = Self.state(forPrefix: String(word.dropFirst())) else {
                words.append(word)
                continue
            }
            if !states.contains(state) { states.append(state) }
        }
        self.words = words
        self.states = states
        pendingStateToken = pending
    }

    /// The states a typed prefix could become, in palette order. A bare `$` offers all of them.
    public static func states(matchingPrefix prefix: String) -> [JumpPaletteStateToken] {
        let lowered = prefix.lowercased()
        return JumpPaletteStateToken.allCases.filter { $0.rawValue.hasPrefix(lowered) }
    }

    /// An empty prefix never completes a word, so `$ ` is a literal `$` rather than "every state".
    private static func state(forPrefix prefix: String) -> JumpPaletteStateToken? {
        prefix.isEmpty ? nil : states(matchingPrefix: prefix).first
    }

    /// The field text after picking a suggestion: the word being typed becomes `$token ` and the
    /// words before it stay as typed.
    public func completing(_ token: JumpPaletteStateToken, in text: String) -> String {
        guard pendingStateToken != nil else {
            let separator = text.isEmpty || text.last?.isWhitespace == true ? "" : " "
            return text + separator + token.token + " "
        }
        var start = text.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
        // The contents-mode `!` is attached to the first word, and has to survive the replacement.
        if start < text.endIndex, text[start] == "!" { start = text.index(after: start) }
        return String(text[..<start]) + token.token + " "
    }
}

public enum JumpPaletteSection: String, Sendable {
    case recent
    case folders
    case workspaces
    case terminals
    case browsers
    case conversations
    case actions
    case terminalOutput
    case browserPages
    case agentState

    public var title: String {
        switch self {
        case .recent: "Recent"
        case .folders: "Folders"
        case .workspaces: "Workspaces"
        case .terminals: "Terminals"
        case .browsers: "Browsers"
        case .conversations: "Conversations"
        case .actions: "Actions"
        case .terminalOutput: "Terminal output"
        case .browserPages: "Browser pages"
        case .agentState: "Agent state"
        }
    }
}

/// How a line was told apart from lines that read the same, when its row was built.
public struct JumpPaletteLineIdentity: Equatable, Sendable {
    /// Lines reading the same that come after this one.
    public let duplicatesAfter: Int
    /// Every line reading the same, this one included. A host that finds a different number in
    /// newer text cannot tell which line was meant, since the new twin may sit on either side.
    public let identicalLines: Int

    public init(duplicatesAfter: Int, identicalLines: Int) {
        self.duplicatesAfter = duplicatesAfter
        self.identicalLines = identicalLines
    }
}

public struct JumpPaletteRow: Identifiable, Equatable, Sendable {
    public enum Destination: Equatable, Sendable {
        /// `firstWorkspaceID` is where to land; nil for a folder with no workspaces.
        case folder(WorkspaceFolderID, firstWorkspaceID: WorkspaceID?)
        case workspace(WorkspaceID)
        case tab(SessionNavigationItem)
        /// `occurrenceFromEnd` counts the matches of the first query word in the lines after this
        /// one, not the lines. A host stepping a backwards find that many matches, plus one, lands
        /// on the last match inside this line, because the find counts every match on a line.
        ///
        /// `line` tells this line apart from lines that read the same when the host works its
        /// position out again from newer text.
        case contentLine(SessionNavigationItem, occurrenceFromEnd: Int, line: JumpPaletteLineIdentity)
        case stateSuggestion(JumpPaletteStateToken)
        case newConversation
    }

    public let id: String
    public let section: JumpPaletteSection
    public let destination: Destination
    public let title: String
    public let subtitle: String
    /// Where the first query word first appears in `title`, for highlighting.
    public let titleMatch: Range<String.Index>?
    /// The agent state badge. Set for terminal tabs only.
    public let state: JumpPaletteStateToken?

    public init(id: String, section: JumpPaletteSection, destination: Destination, title: String,
                subtitle: String, titleMatch: Range<String.Index>? = nil,
                state: JumpPaletteStateToken? = nil) {
        self.id = id
        self.section = section
        self.destination = destination
        self.title = title
        self.subtitle = subtitle
        self.titleMatch = titleMatch
        self.state = state
    }
}

/// The text a host could read from one tab: terminal scrollback or a browser page's text.
public struct JumpPaletteContentSource: Sendable {
    public let item: SessionNavigationItem
    public let text: String

    public init(item: SessionNavigationItem, text: String) {
        self.item = item
        self.text = text
    }
}

/// A run of consecutive rows in one section, which the palette shows under one header.
public struct JumpPaletteGroup: Equatable, Sendable {
    public let section: JumpPaletteSection
    public let indices: Range<Int>
}

public enum JumpPalette {
    public static let recentLimit = 6
    public static let maximumLinesPerTab = 5
    public static let maximumContentRows = 50
    static let maximumContentTitleLength = 240

    /// Consecutive rows of one section form a group. The view's headers and the keyboard's group
    /// jumps both read groups from here, so they cannot disagree about where one ends.
    public static func groups(of rows: [JumpPaletteRow]) -> [JumpPaletteGroup] {
        var groups: [JumpPaletteGroup] = []
        for (index, row) in rows.enumerated() {
            if let last = groups.last, last.section == row.section {
                groups[groups.count - 1] = JumpPaletteGroup(section: row.section, indices: last.indices.lowerBound..<(index + 1))
            } else {
                groups.append(JumpPaletteGroup(section: row.section, indices: index..<(index + 1)))
            }
        }
        return groups
    }

    /// The row Tab (`direction` 1) or Shift-Tab (-1) selects from `index`: the first row of the next
    /// or previous group, wrapping at the ends. With one group there is nowhere to jump to, so it
    /// steps a row and wraps. Nil for an empty list.
    public static func groupJumpTarget(from index: Int, direction: Int, in rows: [JumpPaletteRow]) -> Int? {
        guard !rows.isEmpty, direction != 0 else { return nil }
        let groups = groups(of: rows)
        let step = direction > 0 ? 1 : -1
        guard groups.count > 1 else {
            return ((index + step) % rows.count + rows.count) % rows.count
        }
        let current = groups.firstIndex { $0.indices.contains(index) } ?? 0
        let target = ((current + step) % groups.count + groups.count) % groups.count
        return groups[target].indices.lowerBound
    }

    /// Rows for everything except text inside tabs, which needs `contentRows`.
    public static func rows(for query: JumpPaletteQuery, in projection: RemoteWorkspaceProjection,
                            recentTabIDs: [TabID]) -> [JumpPaletteRow] {
        if let prefix = query.pendingStateToken {
            return stateSuggestions(matchingPrefix: prefix, in: projection)
        }
        if query.mode == .contents { return [] }

        if query.isEmpty {
            return recentItems(in: projection, recentTabIDs: recentTabIDs)
                .map { tabRow($0, section: .recent, firstWord: nil) }
        }

        let tabs = tabRows(in: projection, query: query)
        if !query.states.isEmpty { return tabs.filter { $0.section == .terminals } }
        return folderRows(in: projection, words: query.words)
            + workspaceRows(in: projection, words: query.words)
            + tabs
    }

    /// The row that starts a new conversation, when the typed words name it.
    public static func newConversationRow(for query: JumpPaletteQuery) -> JumpPaletteRow? {
        let title = "New Conversation"
        guard query.mode != .contents, query.pendingStateToken == nil, query.states.isEmpty, !query.words.isEmpty,
              query.words.allSatisfy({ title.localizedCaseInsensitiveContains($0) }) else { return nil }
        return JumpPaletteRow(id: "action:new-conversation", section: .actions, destination: .newConversation,
                              title: title, subtitle: "Talk to an agent in this workspace",
                              titleMatch: firstMatch(of: query.words.first, in: title))
    }

    /// Lines inside tabs that match a contents-mode query, newest first within each tab.
    public static func contentRows(for query: JumpPaletteQuery,
                                   sources: [JumpPaletteContentSource]) -> [JumpPaletteRow] {
        // A state alone would list every line of every matching terminal, which is not a search.
        guard query.mode == .contents, query.pendingStateToken == nil, !query.words.isEmpty else { return [] }

        let eligible = sources.filter { source in
            guard !query.states.isEmpty else { return true }
            guard source.item.tab.kind == .terminal,
                  let state = JumpPaletteStateToken(activity: source.item.tab.agentActivity)
            else { return false }
            return query.states.contains(state)
        }
        // Terminals fill the row budget before browser pages, whatever order the host supplied.
        let ordered = eligible.filter { $0.item.tab.kind == .terminal }
            + eligible.filter { $0.item.tab.kind != .terminal }

        var rows: [JumpPaletteRow] = []
        for source in ordered {
            guard rows.count < maximumContentRows else { break }
            let remaining = maximumContentRows - rows.count
            rows += contentRows(for: query, source: source, limit: min(maximumLinesPerTab, remaining))
        }
        return rows
    }

    // MARK: - Content

    private static func contentRows(for query: JumpPaletteQuery, source: JumpPaletteContentSource,
                                    limit: Int) -> [JumpPaletteRow] {
        let item = source.item
        let lines = source.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let firstWord = query.words.first
        let context = [item.folderTitle, item.workspaceTitle].filter { !$0.isEmpty }.joined(separator: " · ")
        let subtitle = [item.tab.title, context].filter { !$0.isEmpty }.joined(separator: " · ")
        let isTerminal = item.tab.kind == .terminal

        var rows: [JumpPaletteRow] = []
        // Walking backwards lets the count of later matches build up as lines are visited.
        var laterOccurrences = 0
        var laterLines: [String: Int] = [:]
        let totals = Dictionary(lines.map { (contentTitle(of: String($0)), 1) }, uniquingKeysWith: +)
        for (lineIndex, line) in lines.enumerated().reversed() {
            let text = String(line)
            let occurrence = laterOccurrences
            let title = contentTitle(of: text)
            let duplicatesAfter = laterLines[title, default: 0]
            laterLines[title] = duplicatesAfter + 1
            if let firstWord { laterOccurrences += matchCount(of: firstWord, in: text) }
            guard !text.allSatisfy(\.isWhitespace),
                  query.words.allSatisfy({ text.localizedCaseInsensitiveContains($0) }) else { continue }

            rows.append(JumpPaletteRow(
                id: "content:\(item.id):\(lineIndex)",
                section: isTerminal ? .terminalOutput : .browserPages,
                destination: .contentLine(item, occurrenceFromEnd: firstWord == nil ? 0 : occurrence,
                                          line: JumpPaletteLineIdentity(
                                            duplicatesAfter: duplicatesAfter,
                                            identicalLines: totals[title, default: 1])),
                title: title, subtitle: subtitle, titleMatch: firstMatch(of: firstWord, in: title),
                state: isTerminal ? JumpPaletteStateToken(activity: item.tab.agentActivity) : nil))
            if rows.count >= limit { break }
        }
        return rows
    }

    /// What a content row shows for a line, and so what a row's title is compared against later.
    private static func contentTitle(of line: String) -> String {
        String(trimmingTrailingWhitespace(line).prefix(maximumContentTitleLength))
    }

    /// Counts again against newer text how many matches of `firstWord` sit after the line shown
    /// as `title`, for a host that read the text some time before the row was picked. Output that
    /// arrived in between adds later matches, and the stored count would land the scroll on the
    /// wrong one. Nil when the line cannot be identified in `text`; see `locate`.
    public static func occurrenceFromEnd(ofLineTitled title: String, identity: JumpPaletteLineIdentity,
                                         firstWord: String, in text: String) -> Int? {
        let lines = textLines(text)
        guard let index = locate(title, identity: identity, in: lines) else { return nil }
        return lines[(index + 1)...].reduce(0) { $0 + matchCount(of: firstWord, in: $1) }
    }

    /// How many matches of `firstWord` sit in the lines before the one shown as `title`, which is
    /// how many a forward find has to step over to reach that line's first match. Nil when the
    /// line cannot be identified in `text`; see `locate`.
    public static func matchesBefore(lineTitled title: String, identity: JumpPaletteLineIdentity,
                                     firstWord: String, in text: String) -> Int? {
        let lines = textLines(text)
        guard let index = locate(title, identity: identity, in: lines) else { return nil }
        return lines[..<index].reduce(0) { $0 + matchCount(of: firstWord, in: $1) }
    }

    private static func textLines(_ text: String) -> [String] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
    }

    /// The index of the line a row stood for. Lines reading the same are told apart by how many of
    /// them follow, which only holds while the number of them is unchanged: a new twin could have
    /// landed on either side of the picked line, so a different total means the line is not
    /// identified, and a guess would select the wrong one.
    private static func locate(_ title: String, identity: JumpPaletteLineIdentity, in lines: [String]) -> Int? {
        let matching = lines.indices.filter { contentTitle(of: lines[$0]) == title }
        guard matching.count == identity.identicalLines else { return nil }
        let position = matching.count - 1 - identity.duplicatesAfter
        return matching.indices.contains(position) ? matching[position] : nil
    }

    /// Non-overlapping, case-insensitive matches, which is how the terminal's find counts them.
    private static func matchCount(of word: String, in text: String) -> Int {
        guard !word.isEmpty else { return 0 }
        var count = 0
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: word, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            count += 1
            searchStart = found.upperBound
        }
        return count
    }

    private static func trimmingTrailingWhitespace(_ text: String) -> Substring {
        var end = text.endIndex
        while end > text.startIndex, text[text.index(before: end)].isWhitespace {
            end = text.index(before: end)
        }
        return text[..<end]
    }

    // MARK: - Jump

    private static func stateSuggestions(matchingPrefix prefix: String,
                                         in projection: RemoteWorkspaceProjection) -> [JumpPaletteRow] {
        let terminals = projection.workspaces.flatMap(\.groups).flatMap(\.tabs).filter { $0.kind == .terminal }
        return JumpPaletteQuery.states(matchingPrefix: prefix).map { token in
            let count = terminals.filter { JumpPaletteStateToken(activity: $0.agentActivity) == token }.count
            return JumpPaletteRow(id: "state:\(token.rawValue)", section: .agentState,
                                  destination: .stateSuggestion(token), title: token.label,
                                  subtitle: plural(count, "terminal"))
        }
    }

    private static func folderRows(in projection: RemoteWorkspaceProjection,
                                   words: [String]) -> [JumpPaletteRow] {
        projection.folders.compactMap { folder in
            guard words.allSatisfy({ folder.title.localizedCaseInsensitiveContains($0) }) else { return nil }
            let members = projection.workspaces.filter { $0.folderID == folder.id }
            return JumpPaletteRow(id: "folder:\(folder.id)", section: .folders,
                                  destination: .folder(folder.id, firstWorkspaceID: members.first?.id),
                                  title: folder.title, subtitle: plural(members.count, "workspace"),
                                  titleMatch: firstMatch(of: words.first, in: folder.title))
        }
    }

    private static func workspaceRows(in projection: RemoteWorkspaceProjection,
                                      words: [String]) -> [JumpPaletteRow] {
        projection.workspaces.compactMap { workspace in
            let folderTitle = projection.folders.first { $0.id == workspace.folderID }?.title ?? ""
            let searchable = workspace.title + " " + folderTitle
            guard words.allSatisfy({ searchable.localizedCaseInsensitiveContains($0) }) else { return nil }
            let tabs = workspace.groups.flatMap(\.tabs)
            let terminals = tabs.filter { $0.kind == .terminal }.count
            let conversations = tabs.filter { $0.isConversation == true }.count
            let browsers = tabs.count - terminals - conversations
            let counts = [terminals > 0 ? plural(terminals, "terminal") : "",
                          browsers > 0 ? plural(browsers, "browser") : "",
                          conversations > 0 ? plural(conversations, "conversation") : ""]
                .filter { !$0.isEmpty }.joined(separator: ", ")
            return JumpPaletteRow(id: "workspace:\(workspace.id)", section: .workspaces,
                                  destination: .workspace(workspace.id), title: workspace.title,
                                  subtitle: [folderTitle, counts].filter { !$0.isEmpty }.joined(separator: " · "),
                                  titleMatch: firstMatch(of: words.first, in: workspace.title))
        }
    }

    private static func tabRows(in projection: RemoteWorkspaceProjection,
                                query: JumpPaletteQuery) -> [JumpPaletteRow] {
        let rows: [JumpPaletteRow] = sidebarOrderedItems(in: projection).compactMap { item in
            let tab = item.tab
            let state = JumpPaletteStateToken(activity: tab.agentActivity)
            if !query.states.isEmpty {
                guard tab.kind == .terminal, let state, query.states.contains(state) else { return nil }
            }
            guard query.words.allSatisfy({ (tab.title + " " + item.subtitle).localizedCaseInsensitiveContains($0) })
            else { return nil }
            let section: JumpPaletteSection = tab.isConversation == true ? .conversations
                : tab.kind == .terminal ? .terminals : .browsers
            return tabRow(item, section: section, firstWord: query.words.first)
        }
        return rows.filter { $0.section == .terminals } + rows.filter { $0.section == .browsers }
            + rows.filter { $0.section == .conversations }
    }

    /// Every tab in the sidebar's order. `SessionNavigationItem.items` reorders for attention, which
    /// the palette does not want, so its items are looked up by tab and laid out in projection order.
    private static func sidebarOrderedItems(in projection: RemoteWorkspaceProjection) -> [SessionNavigationItem] {
        let byID = Dictionary(SessionNavigationItem.items(in: projection, prioritizeAttention: false)
            .map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return projection.workspaces.flatMap(\.groups).flatMap(\.tabs).compactMap { byID[$0.id] }
    }

    /// Tabs the person actually visited come first, newest visit first. Any slots left are filled
    /// in sidebar order, so a tab nobody opened yet never outranks one they did.
    private static func recentItems(in projection: RemoteWorkspaceProjection,
                                    recentTabIDs: [TabID]) -> [SessionNavigationItem] {
        let ordered = sidebarOrderedItems(in: projection)
        let byID = Dictionary(ordered.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<TabID>()
        let visited = recentTabIDs.compactMap { id -> SessionNavigationItem? in
            guard let item = byID[id], seen.insert(id).inserted else { return nil }
            return item
        }
        let unvisited = ordered.filter { !seen.contains($0.id) }
        return Array((visited + unvisited).prefix(recentLimit))
    }

    private static func tabRow(_ item: SessionNavigationItem, section: JumpPaletteSection,
                               firstWord: String?) -> JumpPaletteRow {
        let isTerminal = item.tab.kind == .terminal
        return JumpPaletteRow(id: "tab:\(item.id)", section: section, destination: .tab(item),
                              title: item.tab.title, subtitle: item.subtitle,
                              titleMatch: firstMatch(of: firstWord, in: item.tab.title),
                              state: isTerminal ? JumpPaletteStateToken(activity: item.tab.agentActivity) : nil)
    }

    private static func firstMatch(of word: String?, in text: String) -> Range<String.Index>? {
        guard let word, !word.isEmpty else { return nil }
        return text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}
