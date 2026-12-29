import Foundation

/// One choice a new conversation starts with that settings can hold, per agent.
public enum ConversationDefaultField: String, CaseIterable, Sendable {
    case profile, model, reasoning, permissions
}

/// Whether a new conversation starts in a worktree of its own, as settings hold it.
public enum ConversationWorktreeDefault: String, Codable, CaseIterable, Hashable, Sendable {
    case script, on, off

    var choice: Bool? {
        switch self {
        case .script: nil
        case .on: true
        case .off: false
        }
    }
}

/// How the choices a new conversation starts with are narrowed and layered. The type itself is
/// declared with the wire types, since the same values are sent to the setup script.
public extension ConversationStartingChoices {
    /// Without a model or reasoning level the agent no longer offers. An empty list says nothing
    /// about what it offers, so the choice stays.
    /// A profile is different: it names one of the setup script's, so one that is not offered,
    /// an empty list included, is left out.
    func limited(toModels models: [String], reasonings: [String], profiles: [String] = []) -> Self {
        var result = self
        if let profile, !profiles.contains(profile) { result.profile = nil }
        if let model, !models.isEmpty, !models.contains(model) { result.model = nil }
        if let reasoning, !reasonings.isEmpty, !reasonings.contains(reasoning) { result.reasoning = nil }
        return result
    }

    /// What a new conversation starts with. Each layer wins over the ones before it: the agent's
    /// own default, this Mac's settings, the setup script's answer for the project (nil when no
    /// script is configured), then what the person picked.
    static func resolve(
        agentDefault: Self, settings: Self, script: Self?, picked: Self
    ) -> Self {
        [settings, script ?? Self(), picked].reduce(agentDefault) { lower, higher in
            Self(profile: higher.profile ?? lower.profile,
                 model: higher.model ?? lower.model,
                 reasoning: higher.reasoning ?? lower.reasoning,
                 permissions: higher.permissions ?? lower.permissions,
                 worktree: higher.worktree ?? lower.worktree)
        }
    }
}

public extension TerminalPreferences {
    /// The stored choice, or empty for the agent's own default.
    subscript(conversation field: ConversationDefaultField, agent agent: ConversationAgent) -> String {
        get { conversationDefaults[agent.value]?[field.rawValue] ?? "" }
        set { conversationDefaults[agent.value, default: [:]][field.rawValue] = newValue.isEmpty ? nil : newValue }
    }

    func conversationChoices(for agent: ConversationAgent) -> ConversationStartingChoices {
        func stored(_ field: ConversationDefaultField) -> String? {
            let value = self[conversation: field, agent: agent]
            return value.isEmpty ? nil : value
        }
        return ConversationStartingChoices(
            profile: stored(.profile),
            model: stored(.model), reasoning: stored(.reasoning),
            permissions: stored(.permissions).map { ConversationPermissions($0) },
            // Only a setup script can make a worktree, and the server refuses one without it.
            worktree: conversationSetupScript.isEmpty ? nil : conversationWorktree.choice)
    }
}

public extension TerminalPreferencesOverrides {
    /// Nil inherits. Empty overrides an inherited choice back to the agent's own default.
    subscript(conversation field: ConversationDefaultField, agent agent: ConversationAgent) -> String? {
        get { conversationDefaults?[agent.value]?[field.rawValue] }
        set {
            var all = conversationDefaults ?? [:]
            var fields = all[agent.value] ?? [:]
            fields[field.rawValue] = newValue
            all[agent.value] = fields.isEmpty ? nil : fields
            conversationDefaults = all.isEmpty ? nil : all
        }
    }
}
