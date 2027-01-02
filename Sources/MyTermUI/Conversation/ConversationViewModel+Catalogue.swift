import Foundation
import MyTermCore

public struct ConversationCaretRequest: Equatable, Sendable {
    public var offset: Int
    /// Distinct per request, so asking for the same position twice still moves the cursor.
    public var sequence: Int
}

/// Which list of commands and skills applies: a started conversation's own, or the one a new
/// conversation would get from this agent in this folder.
public struct ConversationCatalogueKey: Hashable, Sendable {
    var conversation: String?
    var agent: ConversationAgent
    var project: String?
    var profile: String?
}

/// What the menu above the composer is showing; nil there means it is closed.
public enum ConversationSuggestions: Equatable, Sendable {
    case loading
    case unavailable(String)
    /// This trigger lists nothing on this agent, and why.
    case note(String)
    /// The typed token matches nothing and will be sent as it is.
    case noMatch(String)
    case entries([ConversationCatalogueEntry])
}

public struct ConversationArgumentHint: Equatable, Sendable {
    public var command: String
    public var hint: String
}

public enum ConversationSourceFilter: Hashable, Sendable {
    case builtin, project, user
    case plugin(String)
    case other

    init(_ entry: ConversationCatalogueEntry) {
        switch entry.source {
        case .builtin: self = .builtin
        case .project: self = .project
        case .user: self = .user
        case .plugin: self = entry.plugin.map { .plugin($0) } ?? .other
        case .other: self = .other
        }
    }

    public var title: String {
        switch self {
        case .builtin: "Built in"
        case .project: "This project"
        case .user: "Yours"
        case .plugin(let name): name
        case .other: "Other"
        }
    }
}

/// What ends the wait of a held message.
enum ConversationHeldOutcome {
    case listed, asTyped, takenBack
}

extension ConversationViewModel {
    static let catalogueAttempts = 5

    public var canBrowseCatalogue: Bool { session.supports(ConversationFeature.catalogue) }

    var catalogueKey: ConversationCatalogueKey {
        if let conversationID, !choicesAreOpen {
            return ConversationCatalogueKey(conversation: conversationID, agent: agent)
        }
        return ConversationCatalogueKey(
            conversation: nil, agent: agent, project: picks.project, profile: currentProfile)
    }

    /// The list for what is chosen now; another agent's or folder's is never offered.
    public var currentCatalogue: ConversationCatalogue? {
        catalogueOwner == catalogueKey ? catalogue : nil
    }

    private var caretOffset: Int { caret ?? draft.utf16.count }

    /// The command-like token at the caret, found before there is any list to check it against.
    private var typedToken: ConversationCommandQuery? {
        // "$" is only a trigger on agents that have one; on Claude and Grok it is just a character.
        var triggers: [String: ConversationTriggerMode] = ["/": .list]
        if agent != .claude && agent != .grok { triggers["$"] = .list }
        return ConversationCommandQuery(
            text: draft, caret: caretOffset,
            catalogue: ConversationCatalogue(agent: agent, state: .loading, triggers: triggers))
    }

    public var commandQuery: ConversationCommandQuery? {
        guard let catalogue = currentCatalogue, catalogue.state == .ready else { return nil }
        return ConversationCommandQuery(
            text: draft, caret: caretOffset, catalogue: catalogue, unifiedTrigger: unifiedSkillTrigger)
    }

    /// The trigger whose entries "/" is offering in place of its own.
    private var borrowedTrigger: String? {
        currentCatalogue?.triggerBehindSlash(unifiedTrigger: unifiedSkillTrigger)
    }

    /// An entry's name as the person types it.
    public func shownInvocation(_ entry: ConversationCatalogueEntry) -> String {
        agentsOwnTrigger(entry) == nil ? entry.invocation : "/" + entry.name
    }

    /// Set for an entry "/" is standing in for, whether it is listed under that or its own.
    private func agentsOwnTrigger(_ entry: ConversationCatalogueEntry) -> String? {
        guard let borrowedTrigger, entry.trigger == "/" || entry.trigger == borrowedTrigger else { return nil }
        return borrowedTrigger
    }

    /// Says what the agent is given, where that differs from what is shown.
    public func sentAs(_ entry: ConversationCatalogueEntry) -> String? {
        agentsOwnTrigger(entry).map { "sent to \(agentName) as \($0)\(entry.name)" }
    }

    /// The text the agent is to get, or nil when the message is to go back to the composer. A list that has
    /// not arrived holds the message until it does, or the person says what to do; what was typed
    /// is never sent untranslated on its own.
    func translated(_ text: String) async -> String? {
        // Claude and Grok skills are already behind "/", so there is nothing to wait for.
        guard unifiedSkillTrigger, agent != .claude && agent != .grok, text.contains("/") else { return text }
        let key = catalogueKey
        // An earlier failure may have passed, so the list is asked for once more.
        if catalogueOwner == key, catalogueFailure != nil { catalogueOwner = nil }
        if let list = settledCatalogue(for: key) {
            return list.translatingForAgent(text, unifiedTrigger: unifiedSkillTrigger)
        }
        heldMessage = text
        heldKey = key
        defer {
            heldMessage = nil
            heldKey = nil
        }
        let outcome = await withCheckedContinuation { continuation in
            heldRelease = continuation
            Task { await loadCatalogue() }
        }
        switch outcome {
        case .listed:
            // Another list may have arrived, for choices this message was not sent with.
            guard catalogueKey == key, let list = settledCatalogue(for: key) else { return nil }
            return list.translatingForAgent(text, unifiedTrigger: unifiedSkillTrigger)
        case .asTyped: return text
        case .takenBack: return nil
        }
    }

    /// The agent's answer about its list, once it has given one: the list, or that it has none.
    private func settledCatalogue(for key: ConversationCatalogueKey) -> ConversationCatalogue? {
        guard catalogueOwner == key, catalogueFailure == nil, let catalogue, catalogue.state != .loading
        else { return nil }
        return catalogue
    }

    private func releaseHeld(_ outcome: ConversationHeldOutcome) {
        let release = heldRelease
        heldRelease = nil
        release?.resume(returning: outcome)
    }

    public func sendAsTyped() {
        releaseHeld(.asTyped)
    }

    /// Puts a held message back in the composer, unsent.
    public func takeBackHeld() {
        releaseHeld(.takenBack)
    }

    /// For the host to call before it lets go of this model or stops its session. A held message,
    /// released or not, goes back into the draft unsent and its send ends. The draft is restored
    /// once that send has run, so `isSending` says when.
    public func shutDown() {
        isShutDown = true
        reportReading()
        takeBackHeld()
    }

    /// For a host whose closed tab may not have learnt of the conversation its first message starts.
    public func tabClosed() {
        isTabClosed = true
        shutDown()
    }

    /// Why a held message is still waiting, once the list has stopped being asked for.
    public var heldProblem: String? {
        heldMessage != nil && catalogueOwner == catalogueKey ? catalogueFailure : nil
    }

    /// Set while something on screen needs the list; the view fetches it when this changes.
    public var wantedCatalogue: ConversationCatalogueKey? {
        guard isConnected else { return nil }
        let startsWithTrigger = draft.hasPrefix("/") || draft.hasPrefix("$")
        return isShowingCatalogueBrowser || startsWithTrigger || typedToken != nil ? catalogueKey : nil
    }

    public var suggestions: ConversationSuggestions? {
        guard composerDisabledReason == nil, let token = typedToken,
              token.range.lowerBound != dismissedToken else { return nil }
        guard let catalogue = currentCatalogue else {
            if catalogueOwner == catalogueKey, let catalogueFailure { return .unavailable(catalogueFailure) }
            return .loading
        }
        switch catalogue.state {
        case .loading:
            return catalogueFailure.map { .unavailable($0) } ?? .loading
        case .unavailable, .other:
            return .unavailable(catalogue.message ?? "\(agentName) could not list its commands.")
        case .ready:
            guard let query = commandQuery else { return nil }
            if let note = query.note { return .note(note) }
            let matches = query.matches(in: catalogue)
            return matches.isEmpty ? .noMatch(query.trigger + query.query) : .entries(matches)
        }
    }

    private var suggestedEntries: [ConversationCatalogueEntry] {
        if case .entries(let entries) = suggestions { entries } else { [] }
    }

    public var selectedSuggestion: ConversationCatalogueEntry? {
        let entries = suggestedEntries
        return entries.isEmpty ? nil : entries[min(suggestionIndex, entries.count - 1)]
    }

    public func moveSelection(_ step: Int) {
        let count = suggestedEntries.count
        guard count > 0 else { return }
        suggestionIndex = (min(suggestionIndex, count - 1) + step + count) % count
    }

    public func selectSuggestion(_ entry: ConversationCatalogueEntry) {
        suggestionIndex = suggestedEntries.firstIndex { $0.id == entry.id } ?? 0
    }

    /// False when there is nothing to choose from, so the key means what it usually does.
    @discardableResult
    public func insertSelected() -> Bool {
        // A disabled entry leaves the key to do its usual job: Return sends and Tab moves on.
        guard let entry = selectedSuggestion, entry.enabled else { return false }
        insert(entry)
        return true
    }

    public func insert(_ entry: ConversationCatalogueEntry) {
        guard entry.enabled else { return }
        let result: (text: String, caret: Int)
        if let query = commandQuery,
           query.trigger == entry.trigger || query.trigger == "/" && borrowedTrigger == entry.trigger {
            result = query.inserting(entry)
        } else {
            result = splicing(shownInvocation(entry))
        }
        draft = result.text
        caret = result.caret
        caretRequest = ConversationCaretRequest(offset: result.caret, sequence: (caretRequest?.sequence ?? 0) + 1)
        isShowingCatalogueBrowser = false
    }

    /// Puts a name in at the caret when no token is being typed there, as the browser does.
    private func splicing(_ invocation: String) -> (text: String, caret: Int) {
        let units = Array(draft.utf16)
        let at = max(0, min(caretOffset, units.count))
        var before = String(decoding: units[..<at], as: UTF16.self)
        let after = String(decoding: units[at...], as: UTF16.self)
        if let last = before.last, !last.isWhitespace { before += " " }
        before += invocation + " "
        return (before + after.drop { $0 == " " }, before.utf16.count)
    }

    /// Closes the menu for this token and leaves the text; typing another trigger opens it again.
    public func dismissMenu() {
        dismissedToken = typedToken?.range.lowerBound
    }

    func composerTextMoved() {
        suggestionIndex = 0
        if draft.isEmpty { caret = nil }
        composerCaretMoved()
    }

    func composerCaretMoved() {
        if dismissedToken != nil, typedToken?.range.lowerBound != dismissedToken { dismissedToken = nil }
    }

    /// What the command the message starts with takes, while its arguments are being typed.
    public var argumentHint: ConversationArgumentHint? {
        guard suggestions == nil, let catalogue = currentCatalogue,
              let entry = catalogue.entry(startingMessage: draft, unifiedTrigger: unifiedSkillTrigger),
              let hint = entry.displayArgumentHint,
              draft.dropFirst().contains(where: \.isWhitespace) else { return nil }
        return ConversationArgumentHint(command: shownInvocation(entry), hint: hint)
    }

    /// Fetches the list once per agent and folder; `refresh` asks the agent again. A fetch already
    /// running for the same list is waited for.
    public func loadCatalogue(refresh: Bool = false) async {
        guard isConnected else { return }
        let key = catalogueKey
        if let running = runningCatalogue, running.key == key {
            await running.task.value
            return
        }
        let isSettled = catalogueOwner == key
            && (catalogueFailure != nil || catalogue.map { $0.state != .loading } ?? false)
        guard refresh || !isSettled else { return }
        let task = Task { await runCatalogueLoad(key, refresh: refresh) }
        runningCatalogue = (key, task)
        await task.value
        if runningCatalogue?.task == task { runningCatalogue = nil }
    }

    private func runCatalogueLoad(_ key: ConversationCatalogueKey, refresh: Bool) async {
        // The host's defaults can move the choices while a message waits, and the list it was
        // waiting for is then dropped, so nothing else would end the wait.
        defer {
            if let heldKey, heldKey != catalogueKey { releaseHeld(.takenBack) }
        }
        if refresh || catalogueOwner != key { catalogue = nil }
        catalogueOwner = key
        catalogueFailure = nil
        var wait = catalogueBackoff
        for attempt in 1...Self.catalogueAttempts {
            do {
                let result = try await fetchCatalogue(key, refresh: refresh && attempt == 1)
                guard key == catalogueKey else { return }
                catalogue = result
                // Whoever asked, a held message goes once there is an answer.
                guard result.state == .loading else { return releaseHeld(.listed) }
                if attempt < Self.catalogueAttempts {
                    try await Task.sleep(for: wait)
                    wait *= 2
                }
                guard key == catalogueKey else { return }
            } catch {
                guard key == catalogueKey, !(error is CancellationError) else { return }
                catalogueFailure = error.localizedDescription
                return
            }
        }
        catalogueFailure = "\(agentName) is taking too long to list its commands."
    }

    private func fetchCatalogue(_ key: ConversationCatalogueKey, refresh: Bool) async throws -> ConversationCatalogue {
        if let conversation = key.conversation {
            return try await session.catalogue(conversation: conversation, refresh: refresh)
        }
        return try await session.catalogue(
            agent: key.agent, baseFolder: baseFolder, project: key.project, profile: key.profile,
            refresh: refresh)
    }

    // MARK: Browser

    public func openCatalogueBrowser() {
        guard canBrowseCatalogue, composerDisabledReason == nil else { return }
        catalogueSearch = ""
        catalogueKind = nil
        catalogueSource = nil
        isShowingCatalogueBrowser = true
    }

    public var browserEntries: [ConversationCatalogueEntry] {
        searchedEntries.filter { isOfKind($0, catalogueKind) && isFrom($0, catalogueSource) }
    }

    /// What clicking this kind would list: the search and the chosen source apply, not the chosen kind.
    public func catalogueCount(kind: ConversationCatalogueEntryKind?) -> Int {
        searchedEntries.filter { isOfKind($0, kind) && isFrom($0, catalogueSource) }.count
    }

    /// Where the entries come from: built in, project and yours, then the plugins by name. Each count
    /// applies the search and the chosen kind. A search leaves out the sources it finds nothing in,
    /// except the chosen one, which must stay clearable.
    public var catalogueSources: [(source: ConversationSourceFilter, count: Int)] {
        let listed = isSearchingCatalogue ? [] : currentCatalogue?.entries ?? []
        var counts = listed.reduce(into: [ConversationSourceFilter: Int]()) { $0[ConversationSourceFilter($1)] = 0 }
        for entry in searchedEntries where isOfKind(entry, catalogueKind) {
            counts[ConversationSourceFilter(entry), default: 0] += 1
        }
        if let catalogueSource, counts[catalogueSource] == nil { counts[catalogueSource] = 0 }
        func order(_ source: ConversationSourceFilter) -> (Int, String) {
            switch source {
            case .builtin: (0, "")
            case .project: (1, "")
            case .user: (2, "")
            case .plugin(let name): (3, name.lowercased())
            case .other: (4, "")
            }
        }
        return counts.map { (source: $0.key, count: $0.value) }.sorted { order($0.source) < order($1.source) }
    }

    /// The catalogue's size, with how much of it is listed while a search is on.
    public var catalogueFooter: String {
        let entries = currentCatalogue?.entries ?? []
        let off = entries.filter { !$0.enabled }.count
        let total = isSearchingCatalogue ? "\(browserEntries.count) of \(entries.count)" : "\(entries.count) loaded"
        return total + (off > 0 ? " · \(off) off" : "")
    }

    private var wantedSearch: String { catalogueSearch.trimmingCharacters(in: .whitespaces).lowercased() }

    private var isSearchingCatalogue: Bool { !wantedSearch.isEmpty }

    private var searchedEntries: [ConversationCatalogueEntry] {
        let entries = currentCatalogue?.entries ?? []
        let wanted = wantedSearch
        guard !wanted.isEmpty else { return entries }
        return entries.filter { entry in
            entry.displayDescription.lowercased().contains(wanted)
                || ([entry.name] + entry.aliases).contains { $0.lowercased().contains(wanted) }
        }
    }

    private func isOfKind(_ entry: ConversationCatalogueEntry, _ kind: ConversationCatalogueEntryKind?) -> Bool {
        kind == nil || entry.kind == kind
    }

    private func isFrom(_ entry: ConversationCatalogueEntry, _ source: ConversationSourceFilter?) -> Bool {
        source == nil || ConversationSourceFilter(entry) == source
    }

    public var selectedBrowserEntry: ConversationCatalogueEntry? {
        let entries = browserEntries
        return entries.first { $0.id == browserSelection } ?? entries.first
    }

    public func moveBrowserSelection(_ step: Int) {
        let entries = browserEntries
        guard !entries.isEmpty else { return }
        let index = entries.firstIndex { $0.id == browserSelection } ?? 0
        browserSelection = entries[(index + step + entries.count) % entries.count].id
    }

    public func insertBrowserSelection() {
        if let entry = selectedBrowserEntry { insert(entry) }
    }
}
