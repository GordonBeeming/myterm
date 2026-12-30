import AppKit
import Foundation
import MyTermCore
import MyTermPlatform
import Observation

/// What the jump palette is showing. It lives on the model rather than in the view because the
/// ⌘1–9 menu commands have to read the same visible rows the person is looking at.
@MainActor
@Observable
final class JumpPaletteModel {
    var text = ""
    private(set) var query = JumpPaletteQuery(parsing: "")
    var rows: [JumpPaletteRow] = []
    var selectedIndex = 0
    /// True from a contents-mode keystroke until its results arrive.
    var isSearching = false
    var skippedTerminalCount = 0
    var skippedBrowserCount = 0
    /// Bumped whenever the text field should take focus, including after a programmatic text edit.
    private(set) var focusToken: UInt64 = 0
    /// Hover selection is ignored just after an arrow key, so a list scrolling under a resting
    /// pointer does not take the selection back.
    @ObservationIgnored var lastKeyboardMove = Date.distantPast

    /// Terminal scrollback and page text read when contents mode was first entered. Held only
    /// while the palette is open and never written anywhere. Terminals are read at once; pages
    /// are read by a task, which a search that excludes browsers never starts.
    @ObservationIgnored var terminalSnapshot: JumpPaletteTerminalSnapshot?
    @ObservationIgnored var pageTask: Task<JumpPalettePageSnapshot, Never>?
    @ObservationIgnored var searchTask: Task<Void, Never>?
    @ObservationIgnored var searchGeneration: UInt64 = 0
    /// Whatever held the keyboard when the palette opened, so Escape can give it back.
    @ObservationIgnored weak var previousFirstResponder: NSResponder?

    var selectedRow: JumpPaletteRow? {
        rows.indices.contains(selectedIndex) ? rows[selectedIndex] : nil
    }

    func setText(_ newText: String) {
        text = newText
        query = JumpPaletteQuery(parsing: newText)
    }

    func requestFocus() { focusToken &+= 1 }

    /// Drops everything the last presentation read, including the cached tab contents.
    func reset() {
        searchTask?.cancel()
        pageTask?.cancel()
        searchTask = nil
        pageTask = nil
        terminalSnapshot = nil
        searchGeneration &+= 1
        setText("")
        rows = []
        selectedIndex = 0
        isSearching = false
        skippedTerminalCount = 0
        skippedBrowserCount = 0
    }
}

/// The scrollback read from terminals, and how many had no session to read from.
struct JumpPaletteTerminalSnapshot: Sendable {
    var sources: [JumpPaletteContentSource] = []
    var skippedCount = 0
}

/// The text read from browser pages, and how many could not be read.
struct JumpPalettePageSnapshot: Sendable {
    var sources: [JumpPaletteContentSource] = []
    var skippedCount = 0
}

enum JumpPaletteLimits {
    static let terminalCharacters = 200_000
    static let pageCharacters = 100_000
    static let searchDebounce: Duration = .milliseconds(200)
}

@MainActor
extension AppModel {
    // MARK: - Presentation

    /// ⌘K opens the palette and, while it is open, closes it again.
    func toggleJumpPalette(firstResponder: NSResponder? = NSApp?.keyWindow?.firstResponder) {
        if isJumpPalettePresented {
            dismissJumpPalette()
            return
        }
        jumpPalette.reset()
        jumpPalette.previousFirstResponder = Self.focusTarget(for: firstResponder)
        refreshJumpPaletteRows()
        isJumpPalettePresented = true
        jumpPalette.requestFocus()
    }

    /// The control to give focus back to. AppKit edits every text field through one shared field
    /// editor, which the palette's own field reuses, so the editor itself is no use later: it is
    /// the control that owns it, its delegate, that has to be focused again.
    static func focusTarget(for responder: NSResponder?) -> NSResponder? {
        if let editor = responder as? NSTextView, editor.isFieldEditor, let control = editor.delegate as? NSControl {
            return control
        }
        return responder
    }

    /// Closes the palette. Unless the caller is about to navigate, the keyboard goes back to
    /// whatever held it before the palette opened.
    func dismissJumpPalette(restoringFocus: Bool = true) {
        guard isJumpPalettePresented else { return }
        let previous = jumpPalette.previousFirstResponder
        isJumpPalettePresented = false
        jumpPalette.reset()
        if restoringFocus { restoreFocusAfterJumpPalette(to: previous) }
    }

    private func restoreFocusAfterJumpPalette(to previous: NSResponder?) {
        // The same view is only worth returning to while it is still on screen; a pane that was
        // closed or replaced while the palette was open leaves nothing to focus.
        if let view = previous as? NSView, let window = view.window, window.makeFirstResponder(view) {
            return
        }
        guard let tab = selectedTab else { return }
        // Focus alone: re-focusing the pane they were already in is not a visit worth recording.
        if let sessionID = tab.terminalSession?.id {
            terminalSessions[sessionID]?.focus()
        } else if let browserID = tab.browserSession?.id,
                  let webView = browserControllers[browserID]?.webView {
            webView.window?.makeFirstResponder(webView)
        }
    }

    // MARK: - Query

    /// The companion projection with each terminal's state replaced by what its agent last
    /// reported. The companion and the inbox show attention, which drops idle agents and clears a
    /// finished turn once it is read, so `$idle` and `$finished` would never find a real session.
    func jumpPaletteProjection() -> RemoteWorkspaceProjection {
        let base = companionWorkspaceProjection(includingConversations: true)
        // The sidebar lists folders' workspaces and then the unfiled ones, pinned first in each, which
        // is not the order the store keeps them in. The palette's lists follow what the sidebar shows.
        let sidebarOrder = SidebarVisibleRows.workspaceOrder(
            folders: folders, workspaces: workspaces, includingCollapsed: true
        ).map(\.id)
        let position = Dictionary(uniqueKeysWithValues: sidebarOrder.enumerated().map { ($1, $0) })
        return RemoteWorkspaceProjection(
            folders: base.folders,
            workspaces: base.workspaces.sorted {
                position[$0.id, default: Int.max] < position[$1.id, default: Int.max]
            }.map { workspace in
                RemoteWorkspaceItem(
                    id: workspace.id, title: workspace.title, folderID: workspace.folderID,
                    isPinned: workspace.isPinned, color: workspace.color, emoji: workspace.emoji,
                    preferences: workspace.preferences, layout: workspace.layout,
                    focusedGroupID: workspace.focusedGroupID,
                    groups: workspace.groups.map { group in
                        RemoteTabGroupProjection(
                            id: group.id, selectedTabID: group.selectedTabID,
                            tabs: group.tabs.map(jumpPaletteTab)
                        )
                    }
                )
            },
            terminalSnippets: base.terminalSnippets
        )
    }

    private func jumpPaletteTab(_ tab: RemoteTabProjection) -> RemoteTabProjection {
        let activity: AgentActivity?
        switch tab.kind {
        case .browser: return tab
        case .terminal: activity = agentLastReportedActivity[tab.id]
        // The palette's state filters are about terminal agents, so a conversation carries only
        // what was reported for its tab.
        case .conversation: activity = agentAttention[tab.id]
        }
        return RemoteTabProjection(
            id: tab.id, title: tab.title, kind: tab.kind, terminalSessionID: tab.terminalSessionID,
            browserURL: tab.browserURL, workingDirectory: tab.workingDirectory, isRunning: tab.isRunning,
            agentActivity: activity, agentActivityDate: tab.agentActivityDate,
            agentStatusLine: tab.agentStatusLine, agentLastChangeDate: tab.agentLastChangeDate,
            browserProfileStoreID: tab.browserProfileStoreID, conversation: tab.conversation
        )
    }

    func setJumpPaletteText(_ text: String) {
        jumpPalette.setText(text)
        refreshJumpPaletteRows()
    }

    /// Jump rows are cheap enough to rebuild on every keystroke; contents rows wait for a pause
    /// in typing because they search every terminal's scrollback.
    private func refreshJumpPaletteRows() {
        let palette = jumpPalette
        let query = palette.query
        palette.searchTask?.cancel()
        palette.searchTask = nil
        palette.searchGeneration &+= 1
        palette.selectedIndex = 0

        guard query.mode == .contents, query.pendingStateToken == nil else {
            palette.isSearching = false
            palette.rows = JumpPalette.rows(
                for: query, in: jumpPaletteProjection(), recentTabIDs: recentSessionTabIDs
            )
            if offersConversations, let row = JumpPalette.newConversationRow(for: query) {
                palette.rows.append(row)
            }
            return
        }

        // Old rows describe an earlier query, so they go at once rather than staying selectable.
        palette.rows = []
        guard !query.words.isEmpty else {
            palette.isSearching = false
            return
        }
        palette.isSearching = true
        let generation = palette.searchGeneration
        palette.searchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: JumpPaletteLimits.searchDebounce)
            } catch {
                return // A newer keystroke or a dismissal replaced this search.
            }
            await self?.runJumpPaletteContentSearch(query, generation: generation)
        }
    }

    private func runJumpPaletteContentSearch(_ query: JumpPaletteQuery, generation: UInt64) async {
        // The debounce can wake just as the palette closes, so look before reading anything.
        guard isCurrentJumpPaletteSearch(generation) else { return }
        let palette = jumpPalette

        let terminals = palette.terminalSnapshot ?? jumpPaletteTerminalSources()
        palette.terminalSnapshot = terminals
        // A state filter selects terminals only, so it never waits for a page to be read.
        let includesPages = query.states.isEmpty

        let terminalRows = await jumpPaletteContentRows(for: query, sources: terminals.sources)
        guard isCurrentJumpPaletteSearch(generation) else { return }
        palette.skippedTerminalCount = terminals.skippedCount
        palette.skippedBrowserCount = 0
        palette.rows = terminalRows
        palette.selectedIndex = 0
        palette.isSearching = includesPages
        guard includesPages else { return }

        let task = palette.pageTask ?? Task { [self] in await jumpPalettePageSources() }
        palette.pageTask = task
        let pages = await task.value
        guard isCurrentJumpPaletteSearch(generation) else { return }
        // Searched together, so the terminals-first order and the row cap are the core's.
        let rows = await jumpPaletteContentRows(for: query, sources: terminals.sources + pages.sources)
        guard isCurrentJumpPaletteSearch(generation) else { return }
        palette.skippedBrowserCount = pages.skippedCount
        // Same query, more rows: the row someone moved to, or is about to press Return on, stays selected.
        let selectedID = palette.selectedRow?.id
        palette.rows = rows
        palette.selectedIndex = selectedID.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0
        palette.isSearching = false
    }

    private func isCurrentJumpPaletteSearch(_ generation: UInt64) -> Bool {
        !Task.isCancelled && isJumpPalettePresented && jumpPalette.searchGeneration == generation
    }

    private func jumpPaletteContentRows(for query: JumpPaletteQuery,
                                        sources: [JumpPaletteContentSource]) async -> [JumpPaletteRow] {
        // The text is read once, but a terminal can have finished since, so each source takes the
        // tab as it is now and a tab that has gone is dropped.
        let current = Dictionary(
            SessionNavigationItem.items(in: jumpPaletteProjection(), prioritizeAttention: false).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let fresh = sources.compactMap { source in
            current[source.item.id].map { JumpPaletteContentSource(item: $0, text: source.text) }
        }
        return await Task.detached(priority: .userInitiated) {
            JumpPalette.contentRows(for: query, sources: fresh)
        }.value
    }

    /// The scrollback of every terminal that has a session in this process. A shell that has
    /// exited keeps its session, and so its scrollback, which is still on screen in the pane, so it
    /// is searched too. Terminals with no session, such as those of a workspace not opened since
    /// launch, are counted so the palette can say so.
    func jumpPaletteTerminalSources() -> JumpPaletteTerminalSnapshot {
        var snapshot = JumpPaletteTerminalSnapshot()
        for item in SessionNavigationItem.items(in: jumpPaletteProjection(), prioritizeAttention: false)
        where item.tab.kind == .terminal {
            guard let sessionID = item.tab.terminalSessionID, let session = terminalSessions[sessionID] else {
                snapshot.skippedCount += 1
                continue
            }
            let text = session.searchableText(maximumCharacters: JumpPaletteLimits.terminalCharacters)
            snapshot.sources.append(JumpPaletteContentSource(item: item, text: text))
        }
        return snapshot
    }

    /// The text of every browser page that is loaded. The reads run side by side and are cancelled
    /// with this task, which closing the palette does, and it then returns an empty snapshot at once
    /// rather than waiting for WebKit to answer pages nobody will search.
    func jumpPalettePageSources() async -> JumpPalettePageSnapshot {
        let items = SessionNavigationItem.items(in: jumpPaletteProjection(), prioritizeAttention: false)
            .filter { $0.tab.kind != .terminal }
        let browserSessionIDs = Dictionary(
            workspaces.flatMap(\.allTabs).compactMap { tab in
                tab.browserSession.map { (tab.id, $0.id) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        var snapshot = JumpPalettePageSnapshot()
        var pages: [(item: SessionNavigationItem, controller: BrowserSessionController)] = []
        for item in items {
            guard let sessionID = browserSessionIDs[item.id], let controller = browserControllers[sessionID] else {
                snapshot.skippedCount += 1
                continue
            }
            pages.append((item, controller))
        }

        // A task group would be the natural shape, but the compiler's isolation checker crashes on
        // handing it these main-actor controllers. Plain tasks, cancelled with this one, do the same.
        let reads: [Task<String?, Never>] = pages.map { page in
            let controller = page.controller
            return Task {
                await controller.pageTextUnlessCancelled(maximumCharacters: JumpPaletteLimits.pageCharacters)
            }
        }
        let texts: [String?] = await withTaskCancellationHandler {
            var collected: [String?] = []
            for read in reads { collected.append(await read.value) }
            return collected
        } onCancel: {
            for read in reads { read.cancel() }
        }
        if Task.isCancelled { return JumpPalettePageSnapshot() }
        for index in pages.indices {
            guard let text = texts[index] else {
                snapshot.skippedCount += 1
                continue
            }
            snapshot.sources.append(JumpPaletteContentSource(item: pages[index].item, text: text))
        }
        return snapshot
    }

    // MARK: - Selection

    func moveJumpPaletteSelection(_ offset: Int) {
        let palette = jumpPalette
        guard !palette.rows.isEmpty else { return }
        palette.lastKeyboardMove = Date()
        palette.selectedIndex = min(palette.rows.count - 1, max(0, palette.selectedIndex + offset))
    }

    /// Tab and Shift-Tab: the first row of the next or previous group, wrapping at the ends.
    func moveJumpPaletteSelectionByGroup(_ direction: Int) {
        let palette = jumpPalette
        guard let target = JumpPalette.groupJumpTarget(from: palette.selectedIndex, direction: direction,
                                                       in: palette.rows) else { return }
        palette.lastKeyboardMove = Date()
        palette.selectedIndex = target
    }

    func hoverJumpPaletteRow(at index: Int) {
        let palette = jumpPalette
        guard palette.rows.indices.contains(index),
              Date().timeIntervalSince(palette.lastKeyboardMove) > 0.3 else { return }
        palette.selectedIndex = index
    }

    /// ⌘1–9 while the palette is open: the nth visible row, or nothing when there is none.
    func pickJumpPaletteRow(at index: Int) {
        guard jumpPalette.rows.indices.contains(index) else { return }
        open(jumpPalette.rows[index])
    }

    /// The menu commands for ⌘1–9. The same keys pick a workspace until the palette takes them.
    func handleNumberShortcut(_ index: Int) {
        if isJumpPalettePresented {
            pickJumpPaletteRow(at: index)
        } else {
            selectWorkspace(at: index)
        }
    }

    // MARK: - Activation

    func openSelectedJumpPaletteRow() {
        guard let row = jumpPalette.selectedRow else { return }
        open(row)
    }

    func open(_ row: JumpPaletteRow) {
        let query = jumpPalette.query
        if case .stateSuggestion(let token) = row.destination {
            setJumpPaletteText(query.completing(token, in: jumpPalette.text))
            jumpPalette.requestFocus()
            return
        }

        // The palette goes first so the destination's own focus is the last word on focus.
        let previous = jumpPalette.previousFirstResponder
        dismissJumpPalette(restoringFocus: false)
        guard navigate(to: row, query: query) else {
            restoreFocusAfterJumpPalette(to: previous)
            return
        }
    }

    /// Returns false when nothing was navigated to and so nothing took focus: a destination that no
    /// longer exists, or a folder with no workspace to select.
    private func navigate(to row: JumpPaletteRow, query: JumpPaletteQuery) -> Bool {
        switch row.destination {
        case .stateSuggestion:
            return false
        case .newConversation:
            createConversationTab()
            return true
        case .folder(let folderID, let firstWorkspaceID):
            guard folders.contains(where: { $0.id == folderID }) else { return false }
            setFolderExpanded(folderID, isExpanded: true)
            // Nothing is focused by expanding alone, so the caller must put the keyboard back.
            guard let firstWorkspaceID, workspaces.contains(where: { $0.id == firstWorkspaceID }) else {
                return false
            }
            selectWorkspace(firstWorkspaceID)
            return true
        case .workspace(let workspaceID):
            guard workspaces.contains(where: { $0.id == workspaceID }) else { return false }
            expandFolderIfCollapsed(containing: workspaceID)
            selectWorkspace(workspaceID)
            return true
        case .tab(let item):
            return revealJumpPaletteTab(item)
        case .contentLine(let item, _, let line):
            guard revealJumpPaletteTab(item) else { return false }
            revealContentMatch(in: item, query: query, lineTitle: row.title, line: line)
            return true
        }
    }

    /// Returns false when the tab was closed since the row was built.
    private func revealJumpPaletteTab(_ item: SessionNavigationItem) -> Bool {
        guard let workspace = workspaces.first(where: { $0.id == item.workspaceID }),
              workspace.allTabs.contains(where: { $0.id == item.id }) else { return false }
        expandFolderIfCollapsed(containing: item.workspaceID)
        revealTab(item.id, in: item.workspaceID)
        return true
    }

    /// Scrolls to the line a contents row stands for. Whatever the tab printed or loaded since the
    /// row was built is allowed for by finding the line again in the text as it is now; a line that
    /// cannot be found again is not guessed at, and the tab is simply left open.
    private func revealContentMatch(in item: SessionNavigationItem, query: JumpPaletteQuery,
                                    lineTitle: String, line: JumpPaletteLineIdentity) {
        guard let firstWord = query.words.first else { return }
        switch item.tab.kind {
        case .conversation:
            return
        case .terminal:
            guard let sessionID = item.tab.terminalSessionID,
                  let session = terminalSession(for: sessionID) else { return }
            let current = session.searchableText(maximumCharacters: JumpPaletteLimits.terminalCharacters)
            guard let occurrence = JumpPalette.occurrenceFromEnd(
                ofLineTitled: lineTitle, identity: line, firstWord: firstWord, in: current
            ) else { return }
            session.revealMatch(firstWord, occurrenceFromEnd: occurrence)
        case .browser:
            guard let sessionID = workspaces.first(where: { $0.id == item.workspaceID })?
                .allTabs.first(where: { $0.id == item.id })?.browserSession?.id,
                let controller = browserControllers[sessionID] else { return }
            // Reading the page takes a moment, in which the person may press ⌘F or pick another row.
            // The newer command wins, so this one only goes ahead if nothing has overtaken it.
            let generation = beginBrowserFind(for: sessionID)
            Task { [weak self] in
                let text = await controller.pageText(maximumCharacters: JumpPaletteLimits.pageCharacters)
                guard let self, self.browserFindGenerations[sessionID] == generation else { return }
                // A line that has gone, or sits too far down to step to, still gets the find bar on the
                // word, without a position.
                let occurrence = text.flatMap {
                    JumpPalette.matchesBefore(lineTitled: lineTitle, identity: line, firstWord: firstWord, in: $0)
                }.flatMap { $0 < BrowserSessionController.maximumOccurrenceSteps ? $0 : nil }
                self.requestBrowserFind(in: sessionID, query: firstWord, occurrence: occurrence)
            }
        }
    }

    /// A workspace inside a collapsed folder has no sidebar row to show it selected.
    private func expandFolderIfCollapsed(containing workspaceID: WorkspaceID) {
        guard let folderID = workspaces.first(where: { $0.id == workspaceID })?.folderID,
              let folder = folders.first(where: { $0.id == folderID }), !folder.isExpanded else { return }
        setFolderExpanded(folderID, isExpanded: true)
    }
}
