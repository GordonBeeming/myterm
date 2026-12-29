import MyTermCore
import SwiftUI

struct ConversationComposer: View {
    @Bindable var model: ConversationViewModel
    let isPaneFocused: Bool
    let onFocus: () -> Void
    @Environment(\.conversationIsCompact) private var isCompact
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if let held = model.heldMessage {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        Text("Waiting for \(model.agentName)'s skill list")
                        Text(held).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    .conversationFont(ConversationMetrics.small)
                    Spacer(minLength: 0)
                    Button("Send as typed") { model.sendAsTyped() }
                        .buttonStyle(ConversationButtonStyle())
                }
                .padding(Theme.Spacing.md)
                .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
            }
            if let suggestions = model.suggestions {
                ConversationSuggestionsMenu(model: model, suggestions: suggestions)
            } else if let hint = model.argumentHint {
                (Text(hint.command + "  ") + Text(hint.hint).foregroundStyle(Theme.textSecondary))
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.md)
                    .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                field
                HStack(alignment: .bottom, spacing: Theme.Spacing.sm) {
                    if model.canBrowseCatalogue {
                        Button { model.openCatalogueBrowser() } label: {
                            ConversationChipLabel(caption: nil, value: "/ Browse")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Browse commands and skills")
                    }
                    Spacer(minLength: 0)
                    actions
                }
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
            .disabled(!model.isConnected || model.summary?.archived == true)
            if model.isShowingSettings { pickers }
            settingsLine
        }
        .onKeyPress(.escape) { model.collapseSettings() ? .handled : .ignored }
        .onChange(of: model.wantedCatalogue, initial: true) { _, key in
            if key != nil { Task { await model.loadCatalogue() } }
        }
        .sheet(isPresented: $model.isShowingCatalogueBrowser) {
            ConversationCatalogueBrowser(model: model, isCompact: isCompact)
        }
        #if os(macOS)
        .onAppear { isFocused = isPaneFocused }
        .onChange(of: isPaneFocused) { _, focused in isFocused = focused }
        #endif
        .onChange(of: isFocused) { _, focused in
            if focused { onFocus() }
        }
    }

    private var placeholder: String {
        if let reason = model.composerDisabledReason { return reason }
        if model.conversationID == nil { return "Describe the work…" }
        if model.state.needsPerson {
            return "Tell \(model.agentName) what to do instead…"
        }
        return "Message \(model.agentName)…"
    }

    private var field: some View {
        #if os(macOS)
        // TextEditor, so Shift-Return inserts its own line break at the cursor.
        ZStack(alignment: .topLeading) {
            Text(model.draft.isEmpty ? " " : model.draft + " ")
                .conversationFont()
                // Three lines even when empty; the text's own line height follows Dynamic Type.
                .lineLimit(3...8)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hidden()
                .accessibilityHidden(true)
            if model.draft.isEmpty {
                Text(placeholder)
                    .conversationFont()
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay {
            editor
                .conversationFont()
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .accessibilityLabel(placeholder)
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                    if model.insertSelected() { return .handled }
                    Task { await model.send() }
                    return .handled
                }
                .modifier(ConversationMenuKeys(model: model))
                .onKeyPress(.escape) {
                    if model.suggestions != nil {
                        model.dismissMenu()
                        return .handled
                    }
                    if model.collapseSettings() { return .handled }
                    guard model.canInterrupt else { return .ignored }
                    Task { await model.interrupt() }
                    return .handled
                }
        }
        #else
        ConversationCaretField(model: model) { selection in
            TextField(placeholder, text: $model.draft, selection: selection, axis: .vertical)
        }
            .onKeyPress(keys: [.return]) { press in
                press.modifiers.isDisjoint(with: [.shift, .option]) && model.insertSelected() ? .handled : .ignored
            }
            .onKeyPress(.escape) {
                guard model.suggestions != nil else { return model.collapseSettings() ? .handled : .ignored }
                model.dismissMenu()
                return .handled
            }
            .modifier(ConversationMenuKeys(model: model))
            .lineLimit(3...6)
            .conversationFont()
            .focused($isFocused)
            .frame(minHeight: ConversationMetrics.target)
        #endif
    }

    #if os(macOS)
    /// Only macOS 15 says where the cursor is; before that a command is completed at the end.
    @ViewBuilder private var editor: some View {
        if #available(macOS 15.0, *) {
            ConversationCaretField(model: model) { selection in
                TextEditor(text: $model.draft, selection: selection)
            }
        } else {
            TextEditor(text: $model.draft)
        }
    }
    #endif

    private var actions: some View {
        HStack(spacing: Theme.Spacing.sm) {
            if model.canInterrupt {
                Button { Task { await model.interrupt() } } label: {
                    ConversationChipLabel(caption: nil, value: "Stop")
                }
                .buttonStyle(.plain)
                .disabled(!model.isConnected)
                #if os(macOS)
                .help("Stop (Esc)")
                #endif
            }
            Button { Task { await model.send() } } label: {
                Text(model.canInterrupt ? "Queue" : "Send")
                    .conversationFont(ConversationMetrics.small, weight: .medium)
                    .foregroundStyle(model.canSend ? Theme.onAccent : Theme.textDisabled)
                    .padding(.horizontal, Theme.Spacing.lg)
                    .frame(minHeight: ConversationMetrics.target)
                    .background(model.canSend ? Theme.accent : Theme.controlFill,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.canSend)
        }
    }

    private var pickers: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            ConversationFlowLayout {
                ForEach(model.chips) { chip in
                    ConversationChipView(model: model, chip: chip)
                }
                .disabled(model.isCreating || model.heldMessage != nil)
            }
            .disabled(!model.isConnected || model.summary?.archived == true)
            if let warning = model.settingsSummary.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The project on the left, the settings summary on the right: one line where both fit.
    @ViewBuilder private var settingsLine: some View {
        let summary = ConversationSettingsButton(model: model)
        if model.choicesAreOpen {
            let project = projectRow.disabled(model.isCreating || model.heldMessage != nil)
            if isCompact {
                VStack(alignment: .trailing, spacing: Theme.Spacing.sm) {
                    project.frame(maxWidth: .infinity, alignment: .leading)
                    summary
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Spacing.lg) {
                        project.fixedSize()
                        Spacer(minLength: 0)
                        summary
                    }
                    VStack(alignment: .trailing, spacing: Theme.Spacing.sm) {
                        project.frame(maxWidth: .infinity, alignment: .leading)
                        summary
                    }
                }
            }
        } else {
            summary.frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var projectRow: some View {
        ConversationFlowLayout(spacing: Theme.Spacing.lg) {
            Button { Task { await model.showProjectPicker() } } label: {
                ConversationChipLabel(symbol: "folder", caption: "Project:", value: model.projectName,
                                      showsChevron: true, filled: false)
            }
            .buttonStyle(.plain)
            .help(model.picks.project ?? model.baseFolder)
            .popover(isPresented: regularPicker, arrowEdge: .top) {
                ConversationProjectPicker(model: model).frame(width: 440, height: 360)
            }
            .sheet(isPresented: compactPicker) {
                ConversationProjectPicker(model: model)
                    .presentationDetents([.medium, .large])
                    #if os(macOS)
                    .frame(minWidth: 320, minHeight: 360)
                    #endif
            }
            if model.offersWorktree { worktreeToggle }
        }
    }

    private var worktreeToggle: some View {
        Button { model.setWorktree(!model.usesWorktree) } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: model.usesWorktree ? "checkmark.square" : "square")
                    .accessibilityHidden(true)
                Text("In a new worktree")
            }
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(model.usesWorktree ? Theme.textPrimary : Theme.textSecondary)
            .frame(minHeight: ConversationMetrics.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(model.usesWorktree ? .isSelected : [])
    }

    private var regularPicker: Binding<Bool> {
        Binding(get: { !isCompact && model.isShowingProjectPicker },
                set: { if !$0, !isCompact { model.closeProjectPicker() } })
    }

    private var compactPicker: Binding<Bool> {
        Binding(get: { isCompact && model.isShowingProjectPicker },
                set: { if !$0, isCompact { model.closeProjectPicker() } })
    }
}

private struct ConversationChipView: View {
    let model: ConversationViewModel
    let chip: ConversationChip

    var body: some View {
        if chip.isPicker {
            Menu {
                ForEach(chip.choices) { choice in
                    let note = chip.kind == .permissions
                        ? ConversationWording.permissionsCaption(ConversationPermissions(choice.id), agent: chip.agent) : nil
                    if choice.id == ConversationPermissions.full.value { Divider() }
                    Button {
                        Task { await model.choose(chip.kind, choice.id) }
                    } label: {
                        if choice.id == chip.selected {
                            Label(choice.label, systemImage: "checkmark")
                        } else {
                            Text(choice.label)
                        }
                        if let note { Text(note) }
                    }
                }
            } label: {
                ConversationChipLabel(caption: chip.caption, value: chip.value, showsChevron: true,
                                      tint: chip.isWarning ? Theme.danger : nil)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            // A menu has no hook for opening: the pointer arriving, or the touch, comes just before.
            .onHover { isOver in
                if isOver { Task { await model.loadOptions() } }
            }
            .simultaneousGesture(TapGesture().onEnded { Task { await model.loadOptions() } })
            .accessibilityLabel(chip.accessibilityLabel)
        } else {
            ConversationChipLabel(caption: chip.caption, value: chip.value, filled: false)
        }
    }
}

/// Keeps the view model's cursor and the field's in step.
@available(macOS 15.0, *)
private struct ConversationCaretField<Field: View>: View {
    let model: ConversationViewModel
    @ViewBuilder let field: (Binding<TextSelection?>) -> Field
    @State var selection: TextSelection?

    var body: some View {
        field($selection)
            .onChange(of: selection) { _, selection in
                // The selection can lag the text by an update, so its index is checked first.
                guard let selection, case .selection(let range) = selection.indices,
                      range.upperBound <= model.draft.endIndex else { return }
                model.caret = range.upperBound.utf16Offset(in: model.draft)
            }
            .onChange(of: model.caretRequest) { _, request in
                guard let request else { return }
                selection = TextSelection(
                    insertionPoint: String.Index(utf16Offset: request.offset, in: model.draft))
            }
    }
}

/// The keys that move through and take from the suggestions, left alone while there are none.
private struct ConversationMenuKeys: ViewModifier {
    let model: ConversationViewModel

    func body(content: Content) -> some View {
        content
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onKeyPress(.tab) { model.insertSelected() ? .handled : .ignored }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard model.selectedSuggestion != nil else { return .ignored }
        model.moveSelection(step)
        return .handled
    }
}

/// The choices read as one label; pressing it unfolds the pickers.
private struct ConversationSettingsButton: View {
    let model: ConversationViewModel

    var body: some View {
        let summary = model.settingsSummary
        Button { model.toggleSettings() } label: {
            // The model's name is shortened first, then pieces are dropped.
            ViewThatFits(in: .horizontal) {
                label(summary, profile: true, reasoning: true)
                label(summary, profile: true, reasoning: false)
                label(summary, profile: false, reasoning: false)
            }
            .frame(minHeight: ConversationMetrics.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(summary.accessibilityLabel)
        .accessibilityValue(model.isShowingSettings ? "expanded" : "collapsed")
    }

    private func label(_ summary: ConversationSettingsSummary, profile: Bool, reasoning: Bool) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            if summary.warning != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            }
            agentGlyph
            Text(summary.agent)
            if profile, let name = summary.profile {
                separator
                Image(systemName: "person")
                Text(name)
            }
            if let name = summary.model {
                separator
                Image(systemName: "cpu")
                Text(name)
                    .truncationMode(.middle)
                    // A small ideal width lets the line count as fitting while this name is cut.
                    .frame(minWidth: 0, idealWidth: 72)
                    .layoutPriority(-1)
            }
            if reasoning, let level = summary.reasoning {
                separator
                Text(level)
            }
            separator
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: "shield")
                Text(summary.permissions)
            }
            .foregroundStyle(summary.isFullAccess ? Theme.danger : Theme.textSecondary)
            Image(systemName: model.isShowingSettings ? "chevron.up" : "chevron.down")
                .imageScale(.small)
                .foregroundStyle(Theme.textTertiary)
        }
        .conversationFont(ConversationMetrics.small)
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
    }

    private var separator: some View {
        Text("·").foregroundStyle(Theme.textTertiary)
    }

    @ViewBuilder private var agentGlyph: some View {
        switch model.agent {
        case .claude: AgentIdentityIcon(identity: .claude).frame(width: 14, height: 14)
        case .codex: AgentIdentityIcon(identity: .codex).frame(width: 14, height: 14)
        case .scripted, .other: Image(systemName: "bubble.left")
        }
    }
}
