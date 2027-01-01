import MyTermCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

@MainActor private var isRepeatedQuestionClick: Bool {
    #if os(macOS)
    guard let event = NSApp.currentEvent,
          event.type == .leftMouseDown || event.type == .leftMouseUp else { return false }
    return event.clickCount > 1
    #else
    return false
    #endif
}

struct ConversationPromptCard: View {
    @Bindable var model: ConversationViewModel
    let entry: ConversationPromptEntry
    @State private var isReviewing = false
    @State private var focusReview = false
    @AccessibilityFocusState private var questionFocused: Bool
    private var prompt: ConversationPrompt { entry.request }

    var body: some View {
        if let group = model.promptGroup(for: entry), group.count > 1 {
            // One card for the whole group, where its first question stands in the transcript.
            if group.prompts.first?.id == entry.id {
                if group.isOpen {
                    ConversationQuestionGroupCard(model: model, group: group)
                } else {
                    ForEach(group.prompts) { answered in
                        if let resolution = answered.resolution { resolved(answered.request, resolution) }
                    }
                }
            }
        } else if let resolution = entry.resolution {
            resolved(prompt, resolution)
        } else {
            open
        }
    }

    private func resolved(_ prompt: ConversationPrompt,
                          _ resolution: ConversationPromptResolution) -> some View {
        ConversationResolvedPrompt(model: model, prompt: prompt, resolution: resolution)
    }
}

private struct ConversationResolvedPrompt: View {
    let model: ConversationViewModel
    let prompt: ConversationPrompt
    let resolution: ConversationPromptResolution

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(prompt.title).conversationFont().foregroundStyle(Theme.textSecondary)
            if resolution.outcome == .cleared {
                Text("No longer needed")
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textTertiary)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    Image(systemName: "checkmark").foregroundStyle(Theme.success).accessibilityHidden(true)
                    Text(Self.answer(prompt, resolution)).conversationFont(weight: .medium)
                    if let author = resolution.by, !model.isOwn(author) {
                        Text("Answered by \(ConversationWording.authorLabel(author))")
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textTertiary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.lg)
        .conversationCard(radius: Theme.Radius.field, border: Theme.hairline)
        .accessibilityElement(children: .combine)
    }

    static func answer(_ prompt: ConversationPrompt, _ resolution: ConversationPromptResolution) -> String {
        if let label = resolution.label { return label }
        let labels = (resolution.choices ?? []).map { id in prompt.options.first { $0.id == id }?.label ?? id }
        return labels.isEmpty ? "Answered" : labels.joined(separator: ", ")
    }
}

extension ConversationPromptCard {
    private var open: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if !isReviewing {
                Text(prompt.title)
                    .conversationFont(weight: .semibold)
                    .foregroundStyle(Theme.textStrong)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($questionFocused)
            }
            if !isReviewing, let command = prompt.command {
                Text(command)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.md)
                    .conversationCard(radius: Theme.Radius.control, fill: Theme.paneGround, border: Theme.hairline)
            }
            if !isReviewing, let detail = prompt.detail, prompt.isDetailMarkdown {
                ConversationMarkdownText(markdown: detail, linksFiles: model.openFile != nil)
            } else if !isReviewing, let detail = prompt.detail {
                Text(detail).conversationFont().foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            if prompt.kind == .permission {
                permissionButtons
            } else {
                question
            }
            if let error = model.promptErrors[prompt.prompt] {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.xl)
        .conversationCard(fill: Theme.surface, border: Theme.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(prompt.kind == .permission ? "Permission request" : "Question from \(model.agentName)")
        .onChange(of: isReviewing) { _, reviewing in
            if !reviewing { questionFocused = true }
        }
    }

    private var permissionButtons: some View {
        let choices: [(ConversationDecision.Choice, String)] = [
            (.allow, "Allow once"), (.allowSession, "Allow for this conversation"), (.deny, "Deny"),
        ]
        // The server may offer fewer than the three.
        let offered = choices.filter { choice in
            prompt.options.isEmpty || prompt.options.contains { $0.id == choice.0.rawValue }
        }
        return ConversationFlowLayout(spacing: Theme.Spacing.md) {
            ForEach(offered, id: \.0) { choice, label in
                Button(label) { Task { await model.answer(prompt, decision: .permission(choice)) } }
                    .buttonStyle(ConversationButtonStyle(prominent: choice == .allow))
            }
        }
        .disabled(!model.isLive || model.answeringPrompts.contains(prompt.prompt))
    }

    private var question: some View {
        let isSending = model.answeringPrompts.contains(prompt.prompt)
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if isReviewing {
                ConversationQuestionReview(model: model, entries: [entry], canSubmit: model.canAnswer(prompt),
                                           isSending: isSending, focusOnEntry: $focusReview,
                                           edit: { _ in isReviewing = false }) {
                    Task { await model.answer(prompt) }
                }
            } else {
                ConversationQuestionBody(model: model, prompt: prompt, canContinue: model.canContinue(from: entry),
                                         onContinue: reviewAnswer) {
                    HStack {
                        if prompt.multi == true { ConversationQuestionHint("Choose any that apply") }
                        Spacer(minLength: 0)
                        Button("Review answer", action: reviewAnswer)
                            .buttonStyle(ConversationButtonStyle(prominent: true))
                            .disabled(!model.canContinue(from: entry))
                    }
                }
                .disabled(isSending)
            }
        }
    }

    private func reviewAnswer() {
        guard model.canContinue(from: entry) else { return }
        focusReview = true
        isReviewing = true
    }
}

private struct ConversationQuestionHint: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(Theme.textTertiary)
    }
}

/// The options of one question, the preview of the chosen one, its note and a free answer.
private struct ConversationQuestionBody<Footer: View>: View {
    @Bindable var model: ConversationViewModel
    let prompt: ConversationPrompt
    let canContinue: Bool
    let onContinue: () -> Void
    @ViewBuilder let footer: () -> Footer
    @State private var notingOption: ConversationPromptOption?
    @FocusState private var noteFocused: Bool
    @Environment(\.conversationIsCompact) private var isCompact

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if let option = notingOption, model.canSendNotes {
                noteEditor(for: option)
            } else {
                if prompt.options.contains(where: { $0.preview != nil }) {
                    if isCompact {
                        options
                        preview
                    } else {
                        HStack(alignment: .top, spacing: Theme.Spacing.lg) {
                            options.frame(maxWidth: .infinity)
                            preview.frame(maxWidth: .infinity)
                        }
                    }
                } else {
                    options
                }
                TextField("Something else…", text: Binding(
                    get: { model.promptText[prompt.prompt] ?? "" },
                    set: { model.setQuestionText($0, in: prompt) }), axis: .vertical)
                    .textFieldStyle(.plain)
                    .conversationFont()
                    .lineLimit(1...6)
                    .padding(.horizontal, Theme.Spacing.lg)
                    .padding(.vertical, Theme.Spacing.xs)
                    .frame(minHeight: max(32, ConversationMetrics.target))
                    .conversationCard(radius: Theme.Radius.field)
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.isDisjoint(with: [.shift, .option]) else { return .ignored }
                        onContinue()
                        return .handled
                    }
                    .onSubmit(onContinue)
                footer()
            }
        }
    }

    private var options: some View {
        let selection = model.selectedOptions[prompt.prompt] ?? []
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ForEach(prompt.options) { option in
                let isSelected = selection.contains(option.id)
                HStack(spacing: 0) {
                    Button {
                        guard !isRepeatedQuestionClick else { return }
                        model.selectAndAdvance(option, in: prompt, advance: onContinue)
                    } label: {
                        HStack(spacing: Theme.Spacing.md) {
                            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                                Text(option.label).conversationFont(weight: .medium)
                                if let description = option.description {
                                    Text(description)
                                        .conversationFont(ConversationMetrics.small)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            Spacer(minLength: 0)
                            if isSelected {
                                Image(systemName: "checkmark").foregroundStyle(Theme.accent).accessibilityHidden(true)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, Theme.Spacing.lg)
                        .padding(.vertical, Theme.Spacing.sm)
                        .frame(minHeight: max(36, ConversationMetrics.target))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    if model.canSendNotes {
                        ConversationNoteButton(option: option, isSelected: isSelected) {
                            guard !isRepeatedQuestionClick else { return }
                            model.selectForNote(option, in: prompt)
                            notingOption = option
                        }
                    }
                }
                .conversationCard(radius: Theme.Radius.field,
                                  fill: isSelected ? Theme.selectedFill : .clear,
                                  border: isSelected ? Theme.accent : Theme.hairlineStrong)
                if let problem = model.noteProblem(option.id, of: prompt) {
                    Text(problem).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
                }
            }
        }
    }

    private func noteEditor(for option: ConversationPromptOption) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Label(option.label, systemImage: "checkmark")
                .conversationFont(weight: .medium)
                .foregroundStyle(Theme.accent)
            TextField("Note for the agent", text: Binding(
                get: { model.promptNotes[prompt.prompt]?[option.id] ?? "" },
                set: { model.promptNotes[prompt.prompt, default: [:]][option.id] = $0 }))
                .textFieldStyle(.plain)
                .conversationFont()
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(minHeight: max(36, ConversationMetrics.target))
                .conversationCard(radius: Theme.Radius.field, border: Theme.accent)
                .accessibilityLabel("Note for the agent about \(option.label)")
                .focused($noteFocused)
                .task { noteFocused = true }
                .onSubmit(continueWithNote)
            if let problem = model.noteProblem(option.id, of: prompt) {
                Text(problem).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
            HStack {
                Button("Back to options") { notingOption = nil }
                    .buttonStyle(ConversationButtonStyle())
                Spacer(minLength: 0)
                Button("Answer", action: continueWithNote)
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!canContinue)
            }
        }
    }

    private func continueWithNote() {
        guard canContinue else { return }
        notingOption = nil
        onContinue()
    }

    @ViewBuilder private var preview: some View {
        if let preview = model.previewedOption(of: prompt)?.preview {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                ConversationQuestionHint("Preview of the selected option")
                ScrollView([.horizontal, .vertical]) {
                    Text(preview)
                        .conversationFont(ConversationMetrics.small, mono: true)
                        .textSelection(.enabled)
                        .fixedSize()
                        .padding(Theme.Spacing.md)
                }
                .frame(maxWidth: .infinity, maxHeight: 220, alignment: .leading)
                .conversationCard(radius: Theme.Radius.control, fill: Theme.paneGround, border: Theme.hairline)
            }
        }
    }
}

private struct ConversationNoteButton: View {
    let option: ConversationPromptOption
    let isSelected: Bool
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { isSelected ? "Add note for agent" : "Select and add note for agent" }

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Spacing.xs) {
                if isHovered {
                    Text(title).lineLimit(2)
                }
                Image(systemName: "square.and.pencil").accessibilityHidden(true)
            }
            .conversationFont(ConversationMetrics.small, weight: .medium)
            .foregroundStyle(isHovered ? Theme.accent : Theme.textSecondary)
            .padding(.horizontal, Theme.Spacing.md)
            .frame(minWidth: max(36, ConversationMetrics.target), minHeight: max(36, ConversationMetrics.target))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isHovered)
        .accessibilityLabel("\(title) for \(option.label)")
    }
}

private struct ConversationQuestionReview: View {
    let model: ConversationViewModel
    let entries: [ConversationPromptEntry]
    let canSubmit: Bool
    let isSending: Bool
    @Binding var focusOnEntry: Bool
    let edit: (Int) -> Void
    let submit: () -> Void
    @AccessibilityFocusState private var headingFocused: Bool
    @FocusState private var submitFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text(entries.count == 1 ? "Review answer" : "Review answers")
                .conversationFont(weight: .semibold)
                .foregroundStyle(Theme.textStrong)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($headingFocused)
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if let resolution = entry.resolution {
                    ConversationResolvedPrompt(model: model, prompt: entry.request, resolution: resolution)
                } else {
                    Button {
                        guard !isRepeatedQuestionClick else { return }
                        edit(index)
                    } label: {
                        HStack(alignment: .top, spacing: Theme.Spacing.md) {
                            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                                Text(entry.request.title).conversationFont(weight: .medium)
                                ForEach(Array(model.draftAnswerLines(for: entry.request).enumerated()),
                                        id: \.offset) { _, line in
                                    Text(line).conversationFont().foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text("Edit").conversationFont(weight: .medium).foregroundStyle(Theme.accent)
                                .accessibilityHidden(true)
                        }
                        .multilineTextAlignment(.leading)
                        .padding(Theme.Spacing.md)
                        .frame(minHeight: ConversationMetrics.target)
                        .conversationCard(radius: Theme.Radius.field, border: Theme.hairline)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Edit answer")
                    .disabled(isSending)
                }
            }
            HStack {
                Spacer(minLength: 0)
                VStack {
                    Button(entries.count == 1 ? "Submit answer" : "Submit answers") {
                        guard !isRepeatedQuestionClick else { return }
                        submit()
                    }
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!canSubmit)
                }
                #if os(macOS)
                .focusable(interactions: .edit)
                .focused($submitFocused)
                .onKeyPress(.return, phases: .down) { _ in
                    guard canSubmit else { return .ignored }
                    submit()
                    return .handled
                }
                #endif
                .task {
                    guard focusOnEntry else { return }
                    focusOnEntry = false
                    #if os(macOS)
                    submitFocused = true
                    #endif
                }
            }
        }
        .onAppear { headingFocused = true }
    }
}

/// Questions asked together: one step at a time, and one submit for all of them.
private struct ConversationQuestionGroupCard: View {
    let model: ConversationViewModel
    let group: ConversationPromptGroup
    @State private var focusReview = false
    @AccessibilityFocusState private var questionFocused: Bool

    var body: some View {
        let step = model.questionStep(in: group)
        return VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if step == group.count {
                ConversationQuestionReview(model: model, entries: group.prompts, canSubmit: model.canSubmit(group),
                                           isSending: model.isSubmitting(group), focusOnEntry: $focusReview,
                                           edit: { model.showQuestion($0, in: group) }) {
                    Task { await model.submit(group) }
                }
            } else {
                question(at: step)
                    .disabled(model.isSubmitting(group))
            }
            if let error = group.prompts.compactMap({ model.promptErrors[$0.id] }).first {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.xl)
        .conversationCard(fill: Theme.surface, border: Theme.accent)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Questions from \(model.agentName)")
        .onChange(of: step) { _, step in
            if step < group.count { questionFocused = true }
        }
    }

    @ViewBuilder
    private func question(at step: Int) -> some View {
        let current = group.prompts[step]
        let next = model.nextQuestionStep(after: step, in: group)
        let advance = {
            model.advanceQuestion(from: step, in: group)
            if model.questionStep(in: group) == group.count { focusReview = true }
        }
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            Text("\(model.agentName) is asking \(group.count) things")
                .conversationFont(weight: .semibold)
                .foregroundStyle(Theme.textStrong)
                .accessibilityAddTraits(.isHeader)
            ConversationQuestionHint("Shown on every device · first answer wins")
        }
        steps(current: step)
        if let resolution = current.resolution {
            ConversationResolvedPrompt(model: model, prompt: current.request, resolution: resolution)
            navigation(from: step, toward: next, canContinue: true, advance: advance)
        } else {
            Text(current.request.title)
                .conversationFont(weight: .medium)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($questionFocused)
            if let detail = current.request.detail {
                Text(detail).conversationFont().foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            let canContinue = model.canContinue(from: current)
            ConversationQuestionBody(model: model, prompt: current.request,
                                     canContinue: next != nil && canContinue, onContinue: advance) {
                if current.request.multi == true { ConversationQuestionHint("Choose any that apply") }
                navigation(from: step, toward: next, canContinue: canContinue, advance: advance)
            }
            .id(current.id)
        }
    }

    private func navigation(from step: Int, toward next: Int?, canContinue: Bool,
                            advance: @escaping () -> Void) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Button("Back") { model.showQuestion(step - 1, in: group) }
                .buttonStyle(ConversationButtonStyle())
                .disabled(step == 0)
            Spacer(minLength: 0)
            Button(next == group.count ? "Review answers" : "Next", action: advance)
                .buttonStyle(ConversationButtonStyle(prominent: true))
                .disabled(next == nil || !canContinue)
        }
    }

    private func steps(current: Int) -> some View {
        ConversationFlowLayout(spacing: Theme.Spacing.md) {
            ForEach(Array(group.prompts.enumerated()), id: \.element.id) { index, entry in
                let isDone = model.isDone(entry)
                Button { model.showQuestion(index, in: group) } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: isDone ? "checkmark.circle.fill" : "\(index + 1).circle")
                            .foregroundStyle(isDone ? Theme.success : Theme.textSecondary)
                        Text(entry.request.title).lineLimit(1).frame(maxWidth: 160)
                    }
                    .conversationFont(ConversationMetrics.small, weight: index == current ? .semibold : .regular)
                    .padding(.horizontal, Theme.Spacing.md)
                    .frame(minHeight: ConversationMetrics.target)
                    .background(index == current ? Theme.selectedFill : .clear,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Question \(index + 1) of \(group.count), \(entry.request.title)")
                .accessibilityValue(isDone ? "answered" : "not answered")
                .accessibilityAddTraits(index == current ? .isSelected : [])
            }
        }
    }
}
