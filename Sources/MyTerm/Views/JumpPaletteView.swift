import AppKit
import MyTermCore
import MyTermUI
import SwiftUI

/// The ⌘K palette: one field that jumps to folders, workspaces, terminals and browsers, and with a
/// leading `!` searches what terminals have printed and browser pages say.
struct JumpPaletteView: View {
    let model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private var palette: JumpPaletteModel { model.jumpPalette }

    private enum Layout {
        static let maximumWidth: CGFloat = 680
        static let maximumListHeight: CGFloat = 432
        static let rowHeight: CGFloat = 48
        static let headerHeight: CGFloat = 26
        static let noticeHeight: CGFloat = 96
        static let listPadding: CGFloat = 6
        static let topInset: CGFloat = 72
        static let inputRowHeight: CGFloat = 57
        /// Two text lines (the skipped-tabs line and the key hints) plus padding and a hairline.
        static let footerHeight: CGFloat = 65
        static let bottomMargin: CGFloat = 24
        static let minimumListHeight: CGFloat = 120
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                Color.black.opacity(colorScheme == .dark ? 0.55 : 0.3)
                    .contentShape(Rectangle())
                    .onTapGesture { model.dismissJumpPalette() }
                    .accessibilityHidden(true)
                panel(maximumListHeight: maximumListHeight(in: proxy.size.height))
                    .frame(width: max(320, min(Layout.maximumWidth, proxy.size.width - 32)))
                    .padding(.top, Layout.topInset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onExitCommand { model.dismissJumpPalette() }
    }

    // MARK: - Panel

    /// What is left of the window once the rest of the panel has its share, so a short window
    /// scrolls the list instead of pushing the footer off the bottom.
    private func maximumListHeight(in windowHeight: CGFloat) -> CGFloat {
        let available = windowHeight - Layout.topInset - Layout.inputRowHeight - Layout.footerHeight - Layout.bottomMargin
        return min(Layout.maximumListHeight, max(Layout.minimumListHeight, available))
    }

    private func panel(maximumListHeight: CGFloat) -> some View {
        VStack(spacing: 0) {
            inputRow
            Theme.hairline.frame(height: 1)
            resultsArea(maximumListHeight: maximumListHeight)
            Theme.hairline.frame(height: 1)
            footer
        }
        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.popover))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.popover).stroke(Theme.hairlineStrong, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.popover))
        .shadow(color: .black.opacity(0.5), radius: 32, y: 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Jump palette")
        .accessibilityAddTraits(.isModal)
    }

    private var inputRow: some View {
        let query = palette.query
        let isContents = query.mode == .contents
        return HStack(spacing: Theme.Spacing.md) {
            if isContents {
                Text("Contents")
                    .font(Theme.Font.ui(12, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(Theme.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
            }
            ForEach(query.states, id: \.self) { state in
                Text(state.label)
                    .font(Theme.Font.ui(12, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 8).frame(height: 24)
                    .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                    .accessibilityLabel("Filter: \(state.label)")
            }
            JumpPaletteTextField(
                text: palette.text,
                placeholder: "Jump to a folder, workspace, terminal or browser",
                accessibilityLabel: "Jump to a folder, workspace, terminal or browser",
                focusToken: palette.focusToken,
                onChange: model.setJumpPaletteText,
                onMove: model.moveJumpPaletteSelection,
                onMoveGroup: model.moveJumpPaletteSelectionByGroup,
                onSubmit: model.openSelectedJumpPaletteRow,
                onEscape: { model.dismissJumpPalette() }
            )
            .frame(maxWidth: .infinity)
            if !isContents {
                hintButton("!", label: "contents", help: "Search what terminals printed and what browser pages say") {
                    model.setJumpPaletteText("!" + palette.text)
                    palette.requestFocus()
                }
            }
            if query.states.isEmpty, query.pendingStateToken == nil {
                hintButton("$", label: "agent state", help: "Filter terminals by agent state") {
                    let separator = palette.text.isEmpty || palette.text.last?.isWhitespace == true ? "" : " "
                    model.setJumpPaletteText(palette.text + separator + "$")
                    palette.requestFocus()
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
    }

    private func hintButton(_ symbol: String, label: String, help: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(symbol).font(Theme.Font.mono(12, weight: .medium)).foregroundStyle(Theme.textPrimary)
                Text(label).font(Theme.Font.ui(12)).foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 8).frame(height: 24)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(help)
        .accessibilityLabel("Search \(label)")
    }

    // MARK: - Results

    private func resultsArea(maximumListHeight: CGFloat) -> some View {
        Group {
            if let notice = notice {
                Text(notice)
                    .font(Theme.Font.ui(13))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(16)
                    .frame(height: Layout.noticeHeight)
            } else {
                resultList(maximumHeight: maximumListHeight)
            }
        }
    }

    /// What to say instead of rows, or nil when there are rows to show.
    private var notice: String? {
        let query = palette.query
        if palette.isSearching && palette.rows.isEmpty { return "Searching…" }
        guard palette.rows.isEmpty else { return nil }
        if query.mode == .contents, query.pendingStateToken == nil, query.words.isEmpty {
            return "Keep typing to search what every terminal has printed, scrollback included, and the text of every open browser page. Picking a result jumps to that pane and scrolls to the line."
        }
        if query.isEmpty { return "Nothing to jump to yet." }
        return "Nothing matches \(palette.text.trimmingCharacters(in: .whitespaces))."
    }

    private func resultList(maximumHeight: CGFloat) -> some View {
        let rows = palette.rows
        let groups = JumpPalette.groups(of: rows)
        let contentHeight = CGFloat(rows.count) * Layout.rowHeight
            + CGFloat(groups.count) * Layout.headerHeight + 2 * Layout.listPadding
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.section) { group in
                        Text(group.section.title.uppercased())
                            .font(Theme.Font.ui(11, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(height: Layout.headerHeight, alignment: .bottom)
                            .padding(.horizontal, 10).padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(Array(group.indices), id: \.self) { index in
                            rowButton(rows[index], index: index)
                        }
                    }
                }
                .padding(Layout.listPadding)
            }
            .frame(height: min(maximumHeight, contentHeight))
            .onChange(of: palette.selectedIndex) { _, index in
                guard rows.indices.contains(index) else { return }
                proxy.scrollTo(rows[index].id)
            }
        }
    }

    private func rowButton(_ row: JumpPaletteRow, index: Int) -> some View {
        let isSelected = index == palette.selectedIndex
        return Button { model.open(row) } label: {
            JumpPaletteRowView(row: row, index: index, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .id(row.id)
        .onHover { inside in
            if inside { model.hoverJumpPaletteRow(at: index) }
        }
        .accessibilityLabel(JumpPaletteRowView.accessibilityLabel(for: row))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Footer

    private var footer: some View {
        let isContents = palette.query.mode == .contents
        return VStack(alignment: .leading, spacing: 4) {
            if isContents, !palette.isSearching, let skipped = skippedDescription {
                Text(skipped)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
            }
            HStack(spacing: 14) {
                Text("↑↓ move")
                Text("⇥ next group")
                Text("↩ jump")
                Text("⌘1–9 jump to a row")
                Text("esc close")
                Spacer(minLength: 8)
                if isContents { Text("delete the ! to go back to jumping") }
            }
            .font(Theme.Font.ui(12))
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var skippedDescription: String? {
        var parts: [String] = []
        if palette.skippedTerminalCount > 0 {
            parts.append("\(palette.skippedTerminalCount) terminal\(palette.skippedTerminalCount == 1 ? "" : "s")")
        }
        if palette.skippedBrowserCount > 0 {
            parts.append("\(palette.skippedBrowserCount) browser page\(palette.skippedBrowserCount == 1 ? "" : "s")")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " and ") + " couldn't be searched"
    }
}

// MARK: - Row

/// Draws one row from the values in `JumpPaletteRow` alone, so a selection change does not make
/// every row read the model.
private struct JumpPaletteRowView: View {
    let row: JumpPaletteRow
    let index: Int
    let isSelected: Bool

    private var symbol: String {
        switch row.destination {
        case .folder: "folder"
        case .workspace: "rectangle.split.2x1"
        case .tab(let item), .contentLine(let item, _, _):
            item.tab.isConversation == true ? "bubble.left.and.bubble.right"
                : item.tab.kind == .browser ? "globe" : "terminal"
        case .newConversation: "plus.bubble"
        case .stateSuggestion: "circle"
        }
    }

    private var isContentLine: Bool {
        if case .contentLine = row.destination { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 16))
                .foregroundStyle(isSelected ? Theme.accent : Theme.textSecondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(highlightedTitle)
                    .font(isContentLine ? Theme.Font.mono(12.5) : Theme.Font.ui(13))
                    .foregroundStyle(Theme.textStrong)
                    .lineLimit(1).truncationMode(.tail)
                if !row.subtitle.isEmpty {
                    Text(row.subtitle)
                        .font(Theme.Font.ui(12))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1).truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 48)
        .frame(maxWidth: .infinity)
        .background(isSelected ? Theme.selectedFill : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
    }

    private var highlightedTitle: AttributedString {
        var title = AttributedString(row.title)
        if let match = row.titleMatch, let range = Range(match, in: title) {
            title[range].backgroundColor = Theme.accent.opacity(0.24)
        }
        return title
    }

    @ViewBuilder private var trailing: some View {
        if let state = row.state { StateBadge(state: state) }
        if case .stateSuggestion(let token) = row.destination {
            Text(token.token).font(Theme.Font.mono(12)).foregroundStyle(Theme.textSecondary)
        }
        if index < 9 {
            Text("⌘\(index + 1)")
                .font(Theme.Font.mono(12))
                .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textTertiary)
                .accessibilityHidden(true)
        } else if isSelected {
            Text("↩").font(Theme.Font.mono(12)).foregroundStyle(Theme.textPrimary)
                .accessibilityHidden(true)
        }
    }

    static func accessibilityLabel(for row: JumpPaletteRow) -> String {
        let kind: String
        switch row.destination {
        case .folder: kind = "Folder"
        case .workspace: kind = "Workspace"
        case .tab(let item):
            kind = item.tab.isConversation == true ? "Conversation"
                : item.tab.kind == .browser ? "Browser" : "Terminal"
        case .newConversation: kind = "Action"
        case .contentLine(let item, _, _): kind = item.tab.kind == .browser ? "Browser page text" : "Terminal output"
        case .stateSuggestion: kind = "Agent state filter"
        }
        return [kind, row.title, row.subtitle, row.state?.label ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

private struct StateBadge: View {
    let state: JumpPaletteStateToken

    var body: some View {
        Text(state.label)
            .font(Theme.Font.ui(11, weight: .medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7).frame(height: 20)
            .background(background, in: Capsule())
            .accessibilityHidden(true)
    }

    private var foreground: Color {
        switch state {
        case .reply: Theme.onAccent
        case .working: Theme.accent
        case .finished: Theme.success
        case .idle: Theme.textSecondary
        }
    }

    private var background: Color {
        switch state {
        case .reply: Theme.accent
        case .working: Theme.accent.opacity(0.16)
        case .finished: Theme.success.opacity(0.16)
        case .idle: Theme.controlFill
        }
    }
}

// MARK: - Text field

/// An AppKit field so arrow keys, tab, return and escape reach the palette without the field losing
/// focus, which a SwiftUI `TextField` cannot promise on every macOS release this app supports.
private struct JumpPaletteTextField: NSViewRepresentable {
    let text: String
    let placeholder: String
    let accessibilityLabel: String
    let focusToken: UInt64
    let onChange: (String) -> Void
    let onMove: (Int) -> Void
    let onMoveGroup: (Int) -> Void
    let onSubmit: () -> Void
    let onEscape: () -> Void

    private static let font = NSFont(name: "Geist", size: 16) ?? .systemFont(ofSize: 16)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = JumpPaletteNSTextField(string: text)
        field.delegate = context.coordinator
        field.onJoinWindow = { [weak field, weak coordinator = context.coordinator] in
            guard let field, let coordinator else { return }
            coordinator.focusIfRequested(field, token: coordinator.parent.focusToken)
        }
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.textColor = NSColor(Theme.textStrong)
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [.foregroundColor: NSColor(Theme.textTertiary), .font: Self.font]
        )
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(accessibilityLabel)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        // A rewrite from outside, such as a picked suggestion, has to reach the live editor.
        if let editor = field.currentEditor() as? NSTextView {
            if editor.string != text {
                editor.string = text
                editor.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            }
        } else if field.stringValue != text {
            field.stringValue = text
        }
        context.coordinator.focusIfRequested(field, token: focusToken)
    }

    /// Keeps menu shortcuts that act on the pane under the palette from firing while it is open.
    final class JumpPaletteNSTextField: NSTextField {
        /// Called once the field is in a window, which can be well after SwiftUI made it.
        var onJoinWindow: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onJoinWindow?() }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            switch JumpPaletteKeyEquivalents.decision(
                characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags
            ) {
            case .swallow: return true
            case .allow: return super.performKeyEquivalent(with: event)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: JumpPaletteTextField
        private var lastFocusedToken: UInt64?

        init(_ parent: JumpPaletteTextField) { self.parent = parent }

        func focusIfRequested(_ field: NSTextField, token: UInt64) {
            guard token != lastFocusedToken else { return }
            DispatchQueue.main.async { [weak self, weak field] in
                // A field that isn't in a window yet keeps the request, and asks again when it is.
                guard let self, let field, let window = field.window, token != self.lastFocusedToken,
                      window.makeFirstResponder(field) else { return }
                self.lastFocusedToken = token
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: editor.string.utf16.count, length: 0)
                }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.onChange(field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.insertTab(_:)): parent.onMoveGroup(1)
            case #selector(NSResponder.insertBacktab(_:)): parent.onMoveGroup(-1)
            case #selector(NSResponder.cancelOperation(_:)): parent.onEscape()
            default: return false
            }
            return true
        }
    }
}
