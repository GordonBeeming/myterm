import MyTermCore
import SwiftUI

struct ConversationProjectPicker: View {
    @Bindable var model: ConversationViewModel
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: Theme.Spacing.sm) {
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
                    .accessibilityLabel("Project")
                    .onSubmit { Task { await model.chooseHighlighted() } }
                    .onKeyPress(.downArrow) {
                        model.moveHighlight(by: 1)
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        model.moveHighlight(by: -1)
                        return .handled
                    }
                Text("in \(model.baseFolder)")
                    .conversationFont(ConversationMetrics.caption, mono: true)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: 160, alignment: .trailing)
            }
            .padding(.horizontal, Theme.Spacing.md)
            .frame(minHeight: max(34, ConversationMetrics.target))
            .conversationCard(radius: Theme.Radius.field, fill: Theme.paneGround, border: Theme.accent)
            if let error = model.foldersError {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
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
        .onAppear { isFocused = true }
        .onChange(of: model.folderFilter) { model.folderFilterChanged() }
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
                    Text("Stay in the workspace folder itself")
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
