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
    /// while the palette is open and never written anywhere.
    @ObservationIgnored var gatherTask: Task<JumpPaletteSourceSnapshot, Never>?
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
        gatherTask?.cancel()
        searchTask = nil
        gatherTask = nil
        searchGeneration &+= 1
        setText("")
        rows = []
        selectedIndex = 0
        isSearching = false
        skippedTerminalCount = 0
        skippedBrowserCount = 0
    }
}

/// The text read from open tabs, and how many tabs could not be read.
struct JumpPaletteSourceSnapshot: Sendable {
    var sources: [JumpPaletteContentSource] = []
    var skippedTerminalCount = 0
    var skippedBrowserCount = 0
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
        let base = companionWorkspaceProjection()
        return RemoteWorkspaceProjection(
            folders: base.folders,
            workspaces: base.workspaces.map { workspace in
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
        guard tab.kind == .terminal else { return tab }
        return RemoteTabProjection(
            id: tab.id, title: tab.title, kind: tab.kind, terminalSessionID: tab.terminalSessionID,
            browserURL: tab.browserURL, workingDirectory: tab.workingDirectory, isRunning: tab.isRunning,
            agentActivity: agentLastReportedActivity[tab.id], agentActivityDate: tab.agentActivityDate,
            agentStatusLine: tab.agentStatusLine, agentLastChangeDate: tab.agentLastChangeDate,
            browserProfileStoreID: tab.browserProfileStoreID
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
        let snapshot = await jumpPaletteSourceSnapshot()
        guard !Task.isCancelled, jumpPalette.searchGeneration == generation else { return }

        // The text is read once, but a terminal can have finished since, so each source takes the
        // tab as it is now and a tab that has gone is dropped.
        let current = Dictionary(
            SessionNavigationItem.items(in: jumpPaletteProjection(), prioritizeAttention: false).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let sources = snapshot.sources.compactMap { source in
            current[source.item.id].map { JumpPaletteContentSource(item: $0, text: source.text) }
        }
        let rows = await Task.detached(priority: .userInitiated) {
            JumpPalette.contentRows(for: query, sources: sources)
        }.value
        guard !Task.isCancelled, jumpPalette.searchGeneration == generation else { return }

        let palette = jumpPalette
        palette.skippedTerminalCount = snapshot.skippedTerminalCount
        palette.skippedBrowserCount = snapshot.skippedBrowserCount
        palette.rows = rows
        palette.selectedIndex = 0
        palette.isSearching = false
    }

    /// Reads every tab once per presentation; later keystrokes reuse what the first one read.
    private func jumpPaletteSourceSnapshot() async -> JumpPaletteSourceSnapshot {
        if let task = jumpPalette.gatherTask { return await task.value }
        let task = Task { [self] in await jumpPaletteContentSources() }
        jumpPalette.gatherTask = task
        return await task.value
    }

    /// The text of every tab MyTerm can read right now. A terminal needs a running session and a
    /// browser needs a loaded page; the ones without are counted so the palette can say so.
    func jumpPaletteContentSources() async -> JumpPaletteSourceSnapshot {
        let items = SessionNavigationItem.items(in: jumpPaletteProjection(), prioritizeAttention: false)
        let browserSessionIDs = Dictionary(
            workspaces.flatMap(\.allTabs).compactMap { tab in
                tab.browserSession.map { (tab.id, $0.id) }
            },
            uniquingKeysWith: { first, _ in first }
        )

        var snapshot = JumpPaletteSourceSnapshot()
        var pages: [(item: SessionNavigationItem, controller: BrowserSessionController)] = []
        for item in items {
            switch item.tab.kind {
            case .terminal:
                guard let sessionID = item.tab.terminalSessionID,
                      let session = terminalSessions[sessionID] else {
                    snapshot.skippedTerminalCount += 1
                    continue
                }
                let text = session.contentSnapshot(maximumCharacters: JumpPaletteLimits.terminalCharacters)
                snapshot.sources.append(JumpPaletteContentSource(item: item, text: text))
            case .browser:
                guard let sessionID = browserSessionIDs[item.id],
                      let controller = browserControllers[sessionID] else {
                    snapshot.skippedBrowserCount += 1
                    continue
                }
                pages.append((item, controller))
            }
        }

        // Page reads wait on web content, so they run side by side instead of one after another.
        let reads: [Task<String?, Never>] = pages.map { page in
            let controller = page.controller
            return Task { await controller.pageText(maximumCharacters: JumpPaletteLimits.pageCharacters) }
        }
        var texts: [String?] = []
        for read in reads { texts.append(await read.value) }
        for (index, page) in pages.enumerated() {
            guard let text = texts[index] else {
                snapshot.skippedBrowserCount += 1
                continue
            }
            snapshot.sources.append(JumpPaletteContentSource(item: page.item, text: text))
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

    /// Returns false when the destination no longer exists, which is a silent no-op.
    private func navigate(to row: JumpPaletteRow, query: JumpPaletteQuery) -> Bool {
        switch row.destination {
        case .stateSuggestion:
            return false
        case .folder(let folderID, let firstWorkspaceID):
            guard folders.contains(where: { $0.id == folderID }) else { return false }
            setFolderExpanded(folderID, isExpanded: true)
            if let firstWorkspaceID, workspaces.contains(where: { $0.id == firstWorkspaceID }) {
                selectWorkspace(firstWorkspaceID)
            }
            return true
        case .workspace(let workspaceID):
            guard workspaces.contains(where: { $0.id == workspaceID }) else { return false }
            expandFolderIfCollapsed(containing: workspaceID)
            selectWorkspace(workspaceID)
            return true
        case .tab(let item):
            return revealJumpPaletteTab(item)
        case .contentLine(let item, let occurrenceFromEnd, let duplicatesAfter):
            guard revealJumpPaletteTab(item) else { return false }
            revealContentMatch(in: item, query: query, lineTitle: row.title,
                               duplicatesAfter: duplicatesAfter, storedOccurrence: occurrenceFromEnd)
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

    private func revealContentMatch(in item: SessionNavigationItem, query: JumpPaletteQuery,
                                    lineTitle: String, duplicatesAfter: Int, storedOccurrence: Int) {
        guard let firstWord = query.words.first else { return }
        switch item.tab.kind {
        case .terminal:
            guard let sessionID = item.tab.terminalSessionID,
                  let session = terminalSession(for: sessionID) else { return }
            // The text was read when contents mode began and the terminal has kept printing since.
            // Later output holds more matches, so the count is redone against the text as it is now.
            let current = session.contentSnapshot(maximumCharacters: JumpPaletteLimits.terminalCharacters)
            let occurrence = JumpPalette.occurrenceFromEnd(
                ofLineTitled: lineTitle, duplicatesAfter: duplicatesAfter, firstWord: firstWord, in: current)
                ?? storedOccurrence
            session.revealMatch(firstWord, occurrenceFromEnd: occurrence)
        case .browser:
            guard let sessionID = workspaces.first(where: { $0.id == item.workspaceID })?
                .allTabs.first(where: { $0.id == item.id })?.browserSession?.id else { return }
            // The row matched every word somewhere on its line, which a phrase search would not.
            requestBrowserFind(in: sessionID, query: firstWord)
        }
    }

    /// A workspace inside a collapsed folder has no sidebar row to show it selected.
    private func expandFolderIfCollapsed(containing workspaceID: WorkspaceID) {
        guard let folderID = workspaces.first(where: { $0.id == workspaceID })?.folderID,
              let folder = folders.first(where: { $0.id == folderID }), !folder.isExpanded else { return }
        setFolderExpanded(folderID, isExpanded: true)
    }
}
