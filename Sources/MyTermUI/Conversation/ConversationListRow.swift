import MyTermCore
import SwiftUI

/// One conversation in a list: its title, agent and when it last changed. Its state is drawn with
/// the glyphs a terminal's agent has, so every list of agents reads the same way.
public struct ConversationListRow: View {
    private let summary: ConversationSummary

    public init(summary: ConversationSummary) {
        self.summary = summary
    }

    public var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            AgentSlot(attention: summary.state.agentActivity, identity: summary.agent.agentIdentity,
                      showsIdleIdentity: true) {
                Image(systemName: "bubble.left").foregroundStyle(Theme.textTertiary)
            }
            .frame(width: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    Text(summary.title)
                        .conversationFont(weight: .medium)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let updated = summary.updatedDate {
                        Text(updated, format: .relative(presentation: .named))
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                    }
                }
                Text(Self.agentLine(summary))
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
        .frame(maxWidth: .infinity, minHeight: ConversationMetrics.target, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(summary))
    }

    static func agentLine(_ summary: ConversationSummary) -> String {
        [ConversationWording.agentName(summary.agent), summary.profile].compactMap { $0 }.joined(separator: " · ")
    }

    /// The glyph is silent, so the state is said in words.
    static func accessibilityLabel(_ summary: ConversationSummary) -> String {
        var parts = [summary.title, ConversationWording.stateDescription(summary.state), agentLine(summary)]
        if let updated = summary.updatedDate {
            parts.append(updated.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: ", ")
    }
}
