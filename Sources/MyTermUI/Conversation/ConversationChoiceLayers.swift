import MyTermCore

/// The choices for a new conversation, kept apart by where they came from: what the person changed
/// in this pane holds wherever the project goes, and the rest is what the project's folder remembers.
struct ConversationChoiceLayers: Equatable {
    /// What the person changed here, the project included.
    var changes: ConversationPicks
    /// The folder's own set, as it was when the pane landed there.
    private(set) var remembered: ConversationPicks
    /// The agent while the person has not picked one.
    private(set) var openingAgent: ConversationAgent?

    init(changes: ConversationPicks, remembered: ConversationPicks) {
        self.changes = changes
        self.remembered = remembered
        openingAgent = remembered.agent
    }

    var picks: ConversationPicks {
        var picks = changes
        picks.agent = changes.agent ?? openingAgent
        picks.worktree = changes.worktree ?? remembered.worktree
        // A profile, model, reasoning level and permissions belong to the agent they were used with.
        if picks.agent == remembered.agent {
            picks.profile = changes.profile ?? remembered.profile
            picks.model = changes.model ?? remembered.model
            picks.reasoning = changes.reasoning ?? remembered.reasoning
            picks.permissions = changes.permissions ?? remembered.permissions
        }
        return picks
    }

    /// Something was changed that only means anything for the agent it was changed under.
    private var changesHoldAgent: Bool {
        changes.model != nil || changes.reasoning != nil || changes.permissions != nil
    }

    /// Each agent has its own defaults, so nothing changed for the last one carries over. A profile
    /// stays unless the new agent turns out not to offer it.
    mutating func choose(_ agent: ConversationAgent) {
        changes.agent = agent
        changes.model = nil
        changes.reasoning = nil
        changes.permissions = nil
    }

    mutating func move(to project: String?, remembered: ConversationPicks) {
        // Skipping permissions was agreed to for the folder it was picked in.
        if changes.permissions == .skip || changes.permissions == .full { changes.permissions = nil }
        let shown = picks.agent
        changes.project = project
        self.remembered = remembered
        openingAgent = changesHoldAgent ? shown : remembered.agent
    }

    /// Another project's setup script may not allow what was chosen for the last one, or what was
    /// used here before. `asked` is the agent the answer was asked for, nil when the server chose.
    mutating func dropNotOffered(by result: ConversationOptionsResult, asked: ConversationAgent?) {
        // Another agent's catalogs say nothing about this one's choices. A profile cannot be shown
        // without them, though, and what cannot be seen must not be sent.
        let isAnswer = asked == nil || result.defaults.agent == asked
        func limit(_ choices: inout ConversationPicks) {
            if let profile = choices.profile, !isAnswer || !result.profiles.contains(where: { $0.id == profile }) {
                choices.profile = nil
            }
            guard isAnswer else { return }
            if let model = choices.model, !result.models.isEmpty, !result.models.contains(where: { $0.id == model }) {
                choices.model = nil
            }
            if let reasoning = choices.reasoning, !result.reasonings.isEmpty, !result.reasonings.contains(reasoning) {
                choices.reasoning = nil
            }
        }
        let before = picks
        let changedProfile = changes.profile
        limit(&changes)
        if before.agent == remembered.agent { limit(&remembered) }
        // With nothing left that needed the last folder's agent, this folder's own comes back. Its
        // answer is still to come, and is the one that says whether the changed profile stays.
        if !changesHoldAgent { openingAgent = remembered.agent }
        if picks.agent != before.agent { changes.profile = changedProfile }
    }
}
