import Foundation
import MyTermCore

/// Questions an agent asked in one go, answered one screen at a time and sent together.
extension ConversationViewModel {
    /// The host's cap on one note, in UTF-8 bytes.
    static let noteLimit = 2000

    /// A server that does not know notes accepts the answer and drops them, so none are offered.
    public var canSendNotes: Bool { session.supports(ConversationFeature.promptGroups) }

    public func noteProblem(_ option: String, of prompt: ConversationPrompt) -> String? {
        guard canSendNotes, selectedOptions[prompt.prompt]?.contains(option) == true,
              let note = promptNotes[prompt.prompt]?[option],
              note.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count > Self.noteLimit else { return nil }
        return "This note is too long. Shorten it to \(Self.noteLimit) bytes or less."
    }

    func hasNoteProblem(_ prompt: ConversationPrompt) -> Bool {
        prompt.options.contains { noteProblem($0.id, of: prompt) != nil }
    }

    public func promptGroup(for entry: ConversationPromptEntry) -> ConversationPromptGroup? {
        entry.request.group.flatMap { timeline?.promptGroup($0) }
    }

    /// The step on screen: the person's choice, else the first question still waiting.
    public func questionStep(in group: ConversationPromptGroup) -> Int {
        let step = questionSteps[group.id] ?? group.prompts.firstIndex { !isDone($0) }
            ?? group.prompts.count - 1
        return max(0, min(step, group.prompts.count - 1))
    }

    public func showQuestion(_ step: Int, in group: ConversationPromptGroup) {
        questionSteps[group.id] = max(0, min(step, group.prompts.count - 1))
    }

    public func hasAnswer(_ prompt: ConversationPrompt) -> Bool {
        !(selectedOptions[prompt.prompt] ?? []).isEmpty
            || !(promptText[prompt.prompt] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func isDone(_ entry: ConversationPromptEntry) -> Bool {
        !entry.isOpen || hasAnswer(entry.request)
    }

    /// Every question has arrived and each one still open has an answer ready.
    public func canSubmit(_ group: ConversationPromptGroup) -> Bool {
        let open = group.prompts.filter(\.isOpen)
        return isLive && group.prompts.count == group.count && !open.isEmpty
            && open.allSatisfy { hasAnswer($0.request) && !answeringPrompts.contains($0.id) }
    }

    /// The only place a grouped answer leaves this pane. One already answered elsewhere keeps
    /// that answer, since the first one wins.
    public func submit(_ group: ConversationPromptGroup) async {
        guard canSubmit(group) else { return }
        // Checked for every question first: a refusal part way would leave the earlier ones sent.
        if let step = group.prompts.firstIndex(where: { $0.isOpen && hasNoteProblem($0.request) }) {
            showQuestion(step, in: group)
            return
        }
        for entry in group.prompts where entry.isOpen {
            await answer(entry.request)
            if promptErrors[entry.id] != nil { return }
        }
    }

    /// The option whose preview is shown: the one last chosen, while it stays chosen.
    public func previewedOption(of prompt: ConversationPrompt) -> ConversationPromptOption? {
        let chosen = selectedOptions[prompt.prompt] ?? []
        if let last = lastChosenOptions[prompt.prompt], chosen.contains(last) {
            return prompt.options.first { $0.id == last }
        }
        return prompt.options.first { chosen.contains($0.id) }
    }
}
