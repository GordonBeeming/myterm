import MyTermCore
import SwiftUI

struct ConversationProjectPicker: View {
    @Bindable var model: ConversationViewModel
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Text(model.browsedFolder)
                .conversationFont(ConversationMetrics.caption, mono: true)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Spacing.xs)
                .accessibilityLabel("Current folder")
                .accessibilityValue(model.browsedFolder)
            HStack(spacing: Theme.Spacing.sm) {
                parentButton
                filterField
            }
            if let error = model.foldersError {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        if let empty = model.pickerEmptyText {
                            Text(empty)
                                .conversationFont(ConversationMetrics.small)
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, Theme.Spacing.md)
                                .padding(.vertical, Theme.Spacing.sm)
                        }
                        ForEach(Array(model.pickerRows.enumerated()), id: \.element.id) { index, row in
                            if let heading = heading(at: index) {
                                Text(heading)
                                    .conversationFont(ConversationMetrics.caption, weight: .medium)
                                    .foregroundStyle(Theme.textTertiary)
                                    .padding(.top, Theme.Spacing.md)
                                    .padding(.horizontal, Theme.Spacing.md)
                            }
                            button(row, highlighted: index == model.highlightedRow)
                        }
                        if model.folders?.truncated == true {
                            Text("More folders than fit. Type to narrow them.")
                                .conversationFont(ConversationMetrics.caption)
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                }
                .onChange(of: model.highlightedRow) { _, index in
                    let rows = model.pickerRows
                    if rows.indices.contains(index) { proxy.scrollTo(rows[index].id) }
                }
            }
        }
        .padding(Theme.Spacing.md)
        .background(Theme.surfaceRaised)
        // A popover is not yet the key window when it appears, so asking once there is not enough.
        .defaultFocus($isFocused, true)
        .task {
            await Task.yield()
            isFocused = true
        }
        .onChange(of: model.browsedFolder) { isFocused = true }
        .onChange(of: model.folderFilter) { model.folderFilterChanged() }
        .onKeyPress(.escape) {
            model.closeProjectPicker()
            return .handled
        }
    }

    private var parentButton: some View {
        Button { Task { await model.browseUp() } } label: {
            Image(systemName: "arrow.up")
                .foregroundStyle(model.canBrowseUp ? Theme.textSecondary : Theme.textTertiary)
                .frame(width: max(34, ConversationMetrics.target), height: max(34, ConversationMetrics.target))
                .conversationCard(radius: Theme.Radius.field, fill: Theme.paneGround)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.canBrowseUp)
        .keyboardShortcut(.upArrow, modifiers: .command)
        .help("Parent folder (⌘↑)")
        .accessibilityLabel("Parent folder")
    }

    private var filterField: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
            TextField("Filter folders", text: $model.folderFilter)
                .textFieldStyle(.plain)
                .conversationFont()
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($isFocused)
                .accessibilityLabel("Filter folders")
                .onSubmit { Task { await model.chooseHighlighted() } }
                .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                    // Command-Up belongs to the parent button.
                    guard !press.modifiers.contains(.command) else { return .ignored }
                    model.moveHighlight(by: press.key == .downArrow ? 1 : -1)
                    return .handled
                }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(minHeight: max(34, ConversationMetrics.target))
        .conversationCard(radius: Theme.Radius.field, fill: Theme.paneGround, border: Theme.accent)
    }

    private func heading(at index: Int) -> String? {
        let rows = model.pickerRows
        switch rows[index] {
        case .folder: return index == 0 ? "Folders here" : nil
        case .used:
            if index > 0, case .used = rows[index - 1] { return nil }
            return "Used before in this workspace"
        case .elsewhere, .workspace: return nil
        }
    }

    private func button(_ row: ConversationPickerRow, highlighted: Bool) -> some View {
        Button { Task { await model.choose(row) } } label: {
            HStack(spacing: Theme.Spacing.md) {
                switch row {
                case .folder(_, let name, let isRepository, let branch):
                    icon("folder")
                    Text(name)
                    Spacer(minLength: Theme.Spacing.md)
                    if isRepository { detail(["git", branch].compactMap { $0 }.joined(separator: " · ")) }
                case .used(let folder):
                    icon("folder")
                    Text(folder.name)
                    Spacer(minLength: Theme.Spacing.md)
                    if let date = folder.lastUsed {
                        detail(date.formatted(.relative(presentation: .named)))
                    }
                case .elsewhere:
                    icon("plus")
                    Text("Somewhere else on disk…")
                    Spacer(minLength: 0)
                case .workspace:
                    icon("folder.badge.gearshape")
                    Text("Back to the workspace folder")
                    Spacer(minLength: 0)
                }
            }
            .conversationFont()
            .lineLimit(1)
            .padding(.horizontal, Theme.Spacing.md)
            .frame(minHeight: max(32, ConversationMetrics.target))
            .background(highlighted ? Theme.selectedFill : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(highlighted ? .isSelected : [])
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(Theme.textSecondary).frame(width: 18).accessibilityHidden(true)
    }

    private func detail(_ text: String) -> some View {
        Text(text).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.textTertiary)
    }
}
