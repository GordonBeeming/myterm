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
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                field
                HStack(alignment: .bottom, spacing: Theme.Spacing.sm) {
                    ConversationFlowLayout {
                        ForEach(model.chips) { chip in
                            ConversationChipView(model: model, chip: chip)
                        }
                        .disabled(model.isCreating)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    actions
                }
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
            .disabled(!model.isConnected || model.summary?.archived == true)
            if model.choicesAreOpen { projectRow.disabled(model.isCreating) }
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
            TextEditor(text: $model.draft)
                .conversationFont()
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .accessibilityLabel(placeholder)
                .onKeyPress(keys: [.return]) { press in
                    guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                    Task { await model.send() }
                    return .handled
                }
                .onKeyPress(.escape) {
                    guard model.canInterrupt else { return .ignored }
                    Task { await model.interrupt() }
                    return .handled
                }
        }
        #else
        TextField(placeholder, text: $model.draft, axis: .vertical)
            .lineLimit(3...6)
            .conversationFont()
            .focused($isFocused)
            .frame(minHeight: ConversationMetrics.target)
        #endif
    }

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

    private var projectRow: some View {
        ConversationFlowLayout(spacing: Theme.Spacing.lg) {
            Button { Task { await model.showProjectPicker() } } label: {
                ConversationChipLabel(symbol: "folder", caption: "Project", value: model.projectName,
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
                set: { model.isShowingProjectPicker = $0 })
    }

    private var compactPicker: Binding<Bool> {
        Binding(get: { isCompact && model.isShowingProjectPicker },
                set: { model.isShowingProjectPicker = $0 })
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
