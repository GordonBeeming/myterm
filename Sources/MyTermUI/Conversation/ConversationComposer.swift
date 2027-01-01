import MyTermCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import Carbon.HIToolbox
#elseif os(iOS)
import PhotosUI
import UIKit
#endif

struct ConversationComposer: View {
    @Bindable var model: ConversationViewModel
    let isPaneFocused: Bool
    let onFocus: () -> Void
    @Environment(\.conversationIsCompact) private var isCompact
    @FocusState private var isFocused: Bool
    @State private var summaryRowWidth: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ForEach(model.composerRows, id: \.self) { row(for: $0) }
        }
        .onChange(of: model.stateLineKind) { model.expandedStateKind = nil }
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

    @ViewBuilder private func row(for row: ConversationComposerRow) -> some View {
        switch row {
        case .stateLine:
            ConversationStateLineView(model: model, isExpanded: true)
        case .heldMessage:
            if let held = model.heldMessage { heldRow(held) }
        case .suggestions:
            if let suggestions = model.suggestions {
                ConversationSuggestionsMenu(model: model, suggestions: suggestions)
            }
        case .argumentHint:
            if let hint = model.argumentHint { hintRow(hint) }
        case .summary:
            HStack(spacing: Theme.Spacing.lg) {
                if model.stateLine != nil, !model.isStateLineExpanded {
                    ConversationStateLineView(model: model, isExpanded: false)
                }
                Spacer(minLength: 0)
                // Offered the room first, so the state line is what gets cut.
                Group {
                    if model.isShowingSettings {
                        ConversationSettingsEditor(model: model)
                    } else {
                        let reserved = model.stateLine != nil && !model.isStateLineExpanded
                            ? ConversationMetrics.stateLineReserve
                                + (model.state.background.isEmpty ? 0 : ConversationMetrics.backgroundReserve)
                            : 0
                        ConversationSettingsButton(model: model, available: summaryRowWidth - reserved)
                    }
                }
                .layoutPriority(1)
            }
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { summaryRowWidth = $0 }
        case .warning:
            if let warning = model.settingsSummary.warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.danger)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case .box:
            box
        case .project:
            projectRow.disabled(model.isCreating || model.heldMessage != nil)
        }
    }

    private func heldRow(_ held: String) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(model.heldProblem ?? "Waiting for \(model.agentName)'s skill list")
                Text(held).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            .conversationFont(ConversationMetrics.small)
            Spacer(minLength: 0)
            Button("Don't send") { model.takeBackHeld() }
                .buttonStyle(ConversationButtonStyle())
            Button("Send as typed") { model.sendAsTyped() }
                .buttonStyle(ConversationButtonStyle())
        }
        .padding(Theme.Spacing.md)
        .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
    }

    private func hintRow(_ hint: ConversationArgumentHint) -> some View {
        (Text(hint.command + "  ") + Text(hint.hint).foregroundStyle(Theme.textSecondary))
            .conversationFont(ConversationMetrics.small, mono: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Spacing.md)
            .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            if !model.draftImages.isEmpty { ConversationDraftImages(model: model) }
            field
            HStack(alignment: .bottom, spacing: Theme.Spacing.sm) {
                if model.canBrowseCatalogue {
                    Button { model.openCatalogueBrowser() } label: {
                        ConversationChipLabel(caption: nil, value: "/ Browse")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Browse commands and skills")
                }
                if model.imageFiles != nil { ConversationAttachMenu(model: model) }
                Spacer(minLength: 0)
                actions
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
        .disabled(!model.isConnected || model.summary?.archived == true)
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard model.imageFiles != nil, !files.isEmpty else { return false }
            model.addAttachments(files.map { ConversationImageFiles.Source(picked: $0) })
            return true
        }
        .onChange(of: model.isConnected) { _, connected in
            if connected { model.retryFailedAttachments() }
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
                .background(ConversationComposerKeys(model: model))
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
                .onChange(of: model.draft) { model.forgetCaret() }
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
            } else if model.canStopBackground {
                // Without Escape, which is too easily pressed for work that nobody is watching.
                Button { Task { await model.stopBackground() } } label: {
                    ConversationChipLabel(caption: nil, value: "Stop background work")
                }
                .buttonStyle(.plain)
                .disabled(!model.isConnected)
                #if os(macOS)
                .help("Stop everything \(model.agentName) left running")
                #endif
            }
            if model.canSteer {
                Button { Task { await model.send(steer: true) } } label: {
                    ConversationChipLabel(caption: nil, value: "Steer")
                }
                .buttonStyle(.plain)
                .disabled(!model.canSend)
                .keyboardShortcut(sendNow)
                .accessibilityHint("Sends this into the work \(model.agentName) is doing now")
                #if os(macOS)
                .help("Send into the current work (⌘↩)")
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
            .keyboardShortcut(model.canSteer ? nil : sendNow)
        }
    }

    /// Only where the cursor is: another pane's composer has the same shortcut.
    private var sendNow: KeyboardShortcut? {
        isFocused ? KeyboardShortcut(.return, modifiers: .command) : nil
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
                ConversationChipLabel(symbol: symbol, caption: chip.caption, value: chip.value, showsChevron: true,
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
            ConversationChipLabel(symbol: symbol, caption: chip.caption, value: chip.value, filled: false,
                                  tint: chip.isWarning ? Theme.danger : nil)
        }
    }

    /// The glyph the folded summary gives this piece.
    private var symbol: String? {
        switch chip.kind {
        case .model: "cpu"
        case .permissions: "shield"
        case .identity, .agent, .profile, .reasoning: nil
        }
    }
}

#if os(macOS)
/// The native editor and the app menu can handle these keys before SwiftUI sees them.
private struct ConversationComposerKeys: NSViewRepresentable {
    let model: ConversationViewModel

    func makeNSView(context: Context) -> Watcher { Watcher() }

    func updateNSView(_ view: Watcher, context: Context) { view.model = model }

    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }

    final class Watcher: NSView {
        weak var model: ConversationViewModel?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                self?.takes(event) == true ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func takes(_ event: NSEvent) -> Bool {
            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let isReturn = event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter
            let isPaste = modifiers == .command && event.charactersIgnoringModifiers?.lowercased() == "v"
            guard isReturn || isPaste,
                  let window, event.window === window, !isHiddenOrHasHiddenAncestor, let model,
                  let field = window.firstResponder as? NSTextView, field.isEditable, !field.isFieldEditor else { return false }
            // Each pane has a watcher. Check which visible editor owns the first responder.
            let editor = field.enclosingScrollView ?? field as NSView
            guard convert(bounds, to: nil).intersects(editor.convert(editor.bounds, to: nil)) else { return false }
            if isPaste { return ConversationImagePaste.paste(from: .general, into: field, model: model) }

            guard !field.hasMarkedText(), modifiers.isEmpty || modifiers == .command else { return false }
            guard !event.isARepeat else { return true }
            let steer = modifiers == .command
            if !steer, model.insertSelected() { return true }
            Task { await model.send(steer: steer) }
            return true
        }
    }
}
#endif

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

/// The choices read as one label; pressing it opens them for changing where they are.
private struct ConversationSettingsButton: View {
    let model: ConversationViewModel
    /// The room on the row for this label.
    let available: CGFloat
    @State private var widths: [ConversationSettingsSummary.Detail: CGFloat] = [:]

    var body: some View {
        let summary = model.settingsSummary
        Button { model.toggleSettings() } label: {
            label(summary, detail: ConversationSettingsSummary.detail(fitting: available, widths: widths))
                .frame(minHeight: ConversationMetrics.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            // Each length of the label at its own width, to choose between them.
            ZStack {
                ForEach(ConversationSettingsSummary.Detail.allCases, id: \.self) { detail in
                    label(summary, detail: detail)
                        .fixedSize()
                        .onGeometryChange(for: CGFloat.self, of: \.size.width) { widths[detail] = $0 }
                }
            }
            .hidden()
            .accessibilityHidden(true)
        }
        .accessibilityLabel(summary.accessibilityLabel)
        .accessibilityValue("collapsed")
    }

    private func label(_ summary: ConversationSettingsSummary,
                       detail: ConversationSettingsSummary.Detail) -> some View {
        HStack(spacing: Theme.Spacing.xs) {
            if summary.warning != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            }
            ConversationAgentGlyph(agent: model.agent)
            if detail != .glyphForAgent { Text(summary.agent) }
            if detail == .all, let name = summary.profile {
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
            if let level = summary.reasoning {
                separator
                Text(level).fixedSize()
            }
            separator
            HStack(spacing: Theme.Spacing.xs) {
                Image(systemName: "shield")
                Text(summary.permissions)
            }
            .foregroundStyle(summary.isFullAccess ? Theme.danger : Theme.textSecondary)
            Image(systemName: "chevron.down")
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
}

/// The summary opened: what can change is a picker where it sat, the rest reads as before.
private struct ConversationSettingsEditor: View {
    let model: ConversationViewModel

    var body: some View {
        // Wraps only where the pickers cannot share a line, as on a phone.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.sm) { pieces }
            ConversationFlowLayout { pieces }
        }
    }

    @ViewBuilder private var pieces: some View {
        let summary = model.settingsSummary
        let chips = model.chips
        if summary.warning != nil {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.danger)
                .help(summary.warning ?? "")
                .accessibilityLabel(summary.warning ?? "")
        }
        if let agent = chips.first(where: { $0.kind == .agent && $0.isPicker }) {
            picker(agent)
        } else {
            fixed { ConversationAgentGlyph(agent: model.agent); Text(summary.agent) }
        }
        if let profile = chips.first(where: { $0.kind == .profile && $0.isPicker }) {
            picker(profile)
        } else if let name = summary.profile {
            fixed { Image(systemName: "person"); Text(name) }
        }
        ForEach(chips.filter { [.model, .reasoning, .permissions].contains($0.kind) }) { picker($0) }
        Button { model.toggleSettings() } label: {
            Image(systemName: "chevron.up")
                .imageScale(.small)
                .foregroundStyle(Theme.textTertiary)
                .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close conversation settings")
        .accessibilityValue("expanded")
    }

    private func picker(_ chip: ConversationChip) -> some View {
        ConversationChipView(model: model, chip: chip)
            .disabled(model.isCreating || model.heldMessage != nil
                || !model.isConnected || model.summary?.archived == true)
    }

    private func fixed(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: Theme.Spacing.xs) { content() }
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
            .fixedSize()
    }
}

private struct ConversationAgentGlyph: View {
    let agent: ConversationAgent

    var body: some View {
        if let identity = agent.agentIdentity {
            AgentIdentityIcon(identity: identity).frame(width: 14, height: 14)
        } else {
            Image(systemName: "bubble.left")
        }
    }
}
