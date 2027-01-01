import MyTermCore
import SwiftUI

struct ConversationPromptCard: View {
    @Bindable var model: ConversationViewModel
    let entry: ConversationPromptEntry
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
            Text(prompt.title)
                .conversationFont(weight: .semibold)
                .foregroundStyle(Theme.textStrong)
                .accessibilityAddTraits(.isHeader)
            if let command = prompt.command {
                Text(command)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.md)
                    .conversationCard(radius: Theme.Radius.control, fill: Theme.paneGround, border: Theme.hairline)
            }
            if let detail = prompt.detail, prompt.isDetailMarkdown {
                ConversationMarkdownText(markdown: detail, linksFiles: model.openFile != nil)
            } else if let detail = prompt.detail {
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
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ConversationQuestionBody(model: model, prompt: prompt) { Task { await model.answer(prompt) } }
            HStack {
                if prompt.multi == true { ConversationQuestionHint("Choose any that apply") }
                Spacer(minLength: 0)
                Button("Answer") { Task { await model.answer(prompt) } }
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!model.canAnswer(prompt))
            }
        }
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
struct ConversationQuestionBody: View {
    @Bindable var model: ConversationViewModel
    let prompt: ConversationPrompt
    let onSubmit: () -> Void
    @Environment(\.conversationIsCompact) private var isCompact

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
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
                set: { model.promptText[prompt.prompt] = $0 }))
                .textFieldStyle(.plain)
                .conversationFont()
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(minHeight: max(32, ConversationMetrics.target))
                .conversationCard(radius: Theme.Radius.field)
                .onSubmit(onSubmit)
        }
    }

    private var options: some View {
        let selection = model.selectedOptions[prompt.prompt] ?? []
        return VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ForEach(prompt.options) { option in
                let isSelected = selection.contains(option.id)
                Button { model.select(option.id, in: prompt) } label: {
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
                    .conversationCard(radius: Theme.Radius.field,
                                      fill: isSelected ? Theme.selectedFill : .clear,
                                      border: isSelected ? Theme.accent : Theme.hairlineStrong)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                if isSelected, model.canSendNotes {
                    note(for: option)
                    if let problem = model.noteProblem(option.id, of: prompt) {
                        Text(problem).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
                    }
                }
            }
        }
    }

    private func note(for option: ConversationPromptOption) -> some View {
        TextField("Note for the agent", text: Binding(
            get: { model.promptNotes[prompt.prompt]?[option.id] ?? "" },
            set: { model.promptNotes[prompt.prompt, default: [:]][option.id] = $0 }))
            .textFieldStyle(.plain)
            .conversationFont(ConversationMetrics.small)
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(minHeight: max(28, ConversationMetrics.target))
            .conversationCard(radius: Theme.Radius.control, border: Theme.hairline)
            .accessibilityLabel("Note for the agent about \(option.label)")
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

/// Questions asked together: one step at a time, and one submit for all of them.
private struct ConversationQuestionGroupCard: View {
    let model: ConversationViewModel
    let group: ConversationPromptGroup

    var body: some View {
        let step = model.questionStep(in: group)
        let current = group.prompts[step]
        let isLast = step == group.prompts.count - 1
        return VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text("\(model.agentName) is asking \(group.count) things")
                    .conversationFont(weight: .semibold)
                    .foregroundStyle(Theme.textStrong)
                    .accessibilityAddTraits(.isHeader)
                ConversationQuestionHint("Shown on every device · first answer wins")
            }
            steps(current: step)
            Text(current.request.title).conversationFont(weight: .medium)
            if let detail = current.request.detail {
                Text(detail).conversationFont().foregroundStyle(Theme.textSecondary).textSelection(.enabled)
            }
            if let resolution = current.resolution {
                ConversationResolvedPrompt(model: model, prompt: current.request, resolution: resolution)
            } else {
                ConversationQuestionBody(model: model, prompt: current.request) { advance(from: step) }
                    .id(current.id)
                if current.request.multi == true { ConversationQuestionHint("Choose any that apply") }
            }
            if let error = group.prompts.compactMap({ model.promptErrors[$0.id] }).first {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
            }
            HStack(spacing: Theme.Spacing.md) {
                Button("Back") { model.showQuestion(step - 1, in: group) }
                    .buttonStyle(ConversationButtonStyle())
                    .disabled(step == 0)
                Spacer(minLength: 0)
                ConversationQuestionHint("Nothing is sent until the last one")
                if isLast {
                    Button(group.count == 2 ? "Answer both" : "Answer all") {
                        Task { await model.submit(group) }
                    }
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!model.canSubmit(group))
                } else {
                    Button("Next") { advance(from: step) }
                        .buttonStyle(ConversationButtonStyle(prominent: true))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Spacing.xl)
        .conversationCard(fill: Theme.surface, border: Theme.accent)
        .disabled(model.isSubmitting(group))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Questions from \(model.agentName)")
    }

    private func advance(from step: Int) {
        if step == group.prompts.count - 1 {
            Task { await model.submit(group) }
        } else {
            model.showQuestion(step + 1, in: group)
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
