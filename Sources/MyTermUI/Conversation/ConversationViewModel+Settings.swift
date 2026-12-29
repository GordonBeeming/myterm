import Foundation
import MyTermCore

/// The choices as one line, for when they are not being changed.
public struct ConversationSettingsSummary: Equatable, Sendable {
    public var agent: String
    public var profile: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: String
    public var isFullAccess: Bool
    /// Something the person has to know before sending, which the folded row must not hide.
    public var warning: String?

    /// How much of the line is left out to fit, the first pieces to go first. The model's name is
    /// cut before any of it, and reasoning stays: nothing else on screen says it.
    enum Detail: Int, CaseIterable {
        case all, noProfile, glyphForAgent
    }

    func pieces(_ detail: Detail) -> [String] {
        [detail == .glyphForAgent ? nil : agent, detail == .all ? profile : nil, model, reasoning, permissions]
            .compactMap { $0 }
    }

    /// The fullest detail whose width, listed in `Detail` order, fits. Everything until measured.
    static func detail(fitting available: CGFloat, widths: [Detail: CGFloat]) -> Detail {
        guard available > 0 else { return .all }
        return Detail.allCases.first { (widths[$0] ?? 0) <= available } ?? .glyphForAgent
    }

    public var text: String {
        [agent, profile, model, reasoning, permissions].compactMap { $0 }.joined(separator: " · ")
    }

    public var accessibilityLabel: String {
        var parts = [agent]
        if let profile { parts.append("profile \(profile)") }
        if let model { parts.append(model) }
        if let reasoning { parts.append("\(reasoning) reasoning") }
        parts.append("\(permissions) permissions")
        if let warning { parts.append("needs attention: \(warning)") }
        return "Conversation settings: " + parts.joined(separator: ", ")
    }
}

/// The rows of the composer, top to bottom. Under the box there is only the project, and only
/// before the conversation exists; the status strip follows it.
enum ConversationComposerRow: Hashable {
    case stateLine, heldMessage, suggestions, argumentHint, summary, warning, box, project
}

extension ConversationViewModel {
    var composerRows: [ConversationComposerRow] {
        var rows: [ConversationComposerRow] = []
        // Collapsed, the state line shares the summary's row.
        if isStateLineExpanded { rows.append(.stateLine) }
        if heldMessage != nil { rows.append(.heldMessage) }
        if suggestions != nil {
            rows.append(.suggestions)
        } else if argumentHint != nil {
            rows.append(.argumentHint)
        }
        rows.append(.summary)
        // The mark on the summary says there is one; opened, it is said in words.
        if isShowingSettings, settingsSummary.warning != nil { rows.append(.warning) }
        rows.append(.box)
        if choicesAreOpen { rows.append(.project) }
        return rows
    }

    /// The name to show for a model id, from the choices offered for this agent.
    func modelLabel(_ id: String) -> String {
        // Just after a conversation starts, the choices for its folder are still on their way.
        let known = matchingOptions?.models
            ?? (options?.defaults.agent == agent ? options?.models : nil) ?? []
        return Self.modelLabel(id, picked: summary?.model, in: known)
    }

    /// An agent reports the model it resolved a choice to, such as `claude-opus-5-6` for `opus[1m]`.
    /// The choice's label stands for it only while the two still name the same model, so a model the
    /// agent fell back to is never shown under the name of the one that was picked.
    static func modelLabel(_ id: String, picked: String?, in models: [ConversationChoice]) -> String {
        if let exact = models.first(where: { $0.id == id }) { return exact.label }
        guard let picked, let choice = models.first(where: { $0.id == picked }) else { return id }
        let name = picked.prefix { $0 != "[" }
        let resolved = id.prefix { $0 != "[" }
        return resolved == name || resolved.split(separator: "-").contains(name) ? choice.label : id
    }

    public func toggleSettings() {
        isShowingSettings.toggle()
    }

    /// False when there was nothing to fold away, so Escape means what it usually does.
    @discardableResult
    public func collapseSettings() -> Bool {
        guard isShowingSettings else { return false }
        isShowingSettings = false
        return true
    }

    public var settingsSummary: ConversationSettingsSummary {
        let permissions = currentPermissions
        return ConversationSettingsSummary(
            agent: agentName,
            profile: profileLabel,
            model: currentModel.map { modelLabel($0) }
                ?? (matchingOptions?.models.isEmpty == false ? "default model" : nil),
            reasoning: currentReasoning
                ?? (matchingOptions?.reasonings.isEmpty == false ? "default reasoning" : nil),
            permissions: ConversationWording.permissionsName(permissions),
            isFullAccess: permissions == .full,
            warning: settingsWarning)
    }

    private var settingsWarning: String? {
        guard let options = matchingOptions else { return nil }
        if choicesAreOpen {
            // A pick outlives a later answer for the same choices, so it can name a profile now gone.
            if let profile = picks.profile, !options.profiles.contains(where: { $0.id == profile }) {
                return "Profile \(profile) is no longer offered. Pick another before sending."
            }
            let asked = picks.permissions ?? settingsDefaults(agent).permissions
            if asked == .full, !offeredPermissions.contains(.full) {
                return "Full access is turned off on this server, so this will start on "
                    + "\(ConversationWording.permissionsName(currentPermissions))."
            }
        } else if currentPermissions == .full, !offeredPermissions.contains(.full) {
            return "Full access is no longer offered on this server."
        }
        return nil
    }
}
