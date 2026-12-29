import MyTermCore
import SwiftUI

struct ConversationPromptCard: View {
    @Bindable var model: ConversationViewModel
    let entry: ConversationPromptEntry
    private var prompt: ConversationPrompt { entry.request }

    var body: some View {
        if let resolution = entry.resolution {
            resolved(resolution)
        } else {
            open
        }
    }

    private func resolved(_ resolution: ConversationPromptResolution) -> some View {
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
                    if let author = resolution.by {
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
            if let detail = prompt.detail {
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
            }
            TextField("Something else…", text: Binding(
                get: { model.promptText[prompt.prompt] ?? "" },
                set: { model.promptText[prompt.prompt] = $0 }))
                .textFieldStyle(.plain)
                .conversationFont()
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(minHeight: max(32, ConversationMetrics.target))
                .conversationCard(radius: Theme.Radius.field)
                .onSubmit { Task { await model.answer(prompt) } }
            HStack {
                if prompt.multi == true {
                    Text("Choose any that apply")
                        .conversationFont(ConversationMetrics.small)
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer(minLength: 0)
                Button("Answer") { Task { await model.answer(prompt) } }
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!model.canAnswer(prompt))
            }
        }
    }
}
