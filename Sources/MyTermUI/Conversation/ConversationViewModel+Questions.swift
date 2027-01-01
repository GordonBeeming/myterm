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

    /// The index after the last question is the review screen.
    public func questionStep(in group: ConversationPromptGroup) -> Int {
        let step = questionSteps[group.id] ?? group.prompts.firstIndex(where: \.isOpen)
            ?? group.prompts.count - 1
        return min(step, lastQuestionStep(in: group))
    }

    public func showQuestion(_ step: Int, in group: ConversationPromptGroup) {
        questionSteps[group.id] = max(0, min(step, lastQuestionStep(in: group)))
    }

    private func lastQuestionStep(in group: ConversationPromptGroup) -> Int {
        group.prompts.count == group.count ? group.count : group.prompts.count - 1
    }

    func nextQuestionStep(after step: Int, in group: ConversationPromptGroup) -> Int? {
        let indices = group.prompts.indices
        let unanswered = indices.filter { $0 != step && !isDone(group.prompts[$0]) }
        if let next = unanswered.first(where: { $0 > step }) ?? unanswered.first { return next }
        return group.prompts.count == group.count ? group.count : nil
    }

    func advanceQuestion(from step: Int, in group: ConversationPromptGroup) {
        guard group.prompts.indices.contains(step), questionStep(in: group) == step,
              canContinue(from: group.prompts[step]),
              let next = nextQuestionStep(after: step, in: group) else { return }
        showQuestion(next, in: group)
    }

    func canContinue(from entry: ConversationPromptEntry) -> Bool {
        !entry.isOpen || (hasAnswer(entry.request) && !hasNoteProblem(entry.request))
    }

    func selectAndAdvance(_ option: ConversationPromptOption, in prompt: ConversationPrompt,
                          advance: () -> Void) {
        guard !answeringPrompts.contains(prompt.prompt), !submittingPrompts.contains(prompt.prompt) else { return }
        select(option.id, in: prompt)
        if prompt.multi != true, option.preview == nil, !hasNoteProblem(prompt) { advance() }
    }

    func selectForNote(_ option: ConversationPromptOption, in prompt: ConversationPrompt) {
        if selectedOptions[prompt.prompt]?.contains(option.id) != true { select(option.id, in: prompt) }
    }

    public func hasAnswer(_ prompt: ConversationPrompt) -> Bool {
        !(selectedOptions[prompt.prompt] ?? []).isEmpty
            || !(promptText[prompt.prompt] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func draftAnswerLines(for prompt: ConversationPrompt) -> [String] {
        guard case let .question(choices, text, notes) = questionDecision(prompt) else { return [] }
        var lines = prompt.options.filter { choices.contains($0.id) }.flatMap { option in
            [option.label] + (notes?[option.id].map { ["Note — \($0)"] } ?? [])
        }
        if let text { lines.append(text) }
        return lines.isEmpty ? ["Unanswered"] : lines
    }

    public func isDone(_ entry: ConversationPromptEntry) -> Bool {
        !entry.isOpen || hasAnswer(entry.request)
    }

    public func isSubmitting(_ group: ConversationPromptGroup) -> Bool {
        group.prompts.contains { submittingPrompts.contains($0.id) }
    }

    /// Every question has arrived and each one still open has an answer ready.
    public func canSubmit(_ group: ConversationPromptGroup) -> Bool {
        let open = group.prompts.filter(\.isOpen)
        return isLive && !isSubmitting(group) && group.prompts.count == group.count && !open.isEmpty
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
        // Every answer is taken now, as it was checked: the card can change while one is on its way.
        let answers = group.prompts.filter(\.isOpen).map { ($0, questionDecision($0.request)) }
        let locked = Set(answers.map(\.0.id))
        submittingPrompts.formUnion(locked)
        defer { submittingPrompts.subtract(locked) }
        for (entry, decision) in answers {
            await answer(entry.request, decision: decision)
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
