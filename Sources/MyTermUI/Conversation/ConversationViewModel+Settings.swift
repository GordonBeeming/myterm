import Foundation
import MyTermCore

/// The choices as one line, for when the pickers are folded away.
public struct ConversationSettingsSummary: Equatable, Sendable {
    public var agent: String
    public var profile: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: String
    public var isFullAccess: Bool
    /// Something the person has to know before sending, which the folded row must not hide.
    public var warning: String?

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

extension ConversationViewModel {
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
        let models = matchingOptions?.models ?? []
        let permissions = currentPermissions
        return ConversationSettingsSummary(
            agent: agentName,
            profile: profileLabel,
            model: currentModel.map { id in models.first { $0.id == id }?.label ?? id },
            reasoning: currentReasoning,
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
