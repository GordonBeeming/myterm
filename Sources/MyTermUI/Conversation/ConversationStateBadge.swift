import MyTermCore
import SwiftUI

/// A dot and words for a conversation's state, for tabs, lists and the pane's state line.
public struct ConversationStateBadge: View {
    private let state: ConversationState
    private let showsDetail: Bool

    public init(state: ConversationState, showsDetail: Bool = true) {
        self.state = state
        self.showsDetail = showsDetail
    }

    public var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            ConversationStateDot(kind: ConversationWording.shownKind(state))
            Text(showsDetail ? ConversationWording.stateDescription(state) : ConversationWording.stateTitle(state))
                .foregroundStyle(state.needsPerson ? Theme.accent : Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .conversationFont(ConversationMetrics.small)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ConversationWording.stateDescription(state))
    }
}

struct ConversationStateDot: View {
    let kind: ConversationStateKind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        Circle()
            .fill(fill)
            .overlay {
                if kind != .working, kind != .waiting {
                    Circle().strokeBorder(Theme.textDisabled, lineWidth: 1)
                }
            }
            .frame(width: 7, height: 7)
            .opacity(pulses && dimmed ? 0.35 : 1)
            .animation(pulses ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil, value: dimmed)
            .onAppear { dimmed = pulses }
            .onChange(of: pulses) { _, pulses in dimmed = pulses }
            .accessibilityHidden(true)
    }

    private var pulses: Bool { kind == .working && !reduceMotion }

    private var fill: Color {
        switch kind {
        case .working: Theme.textSecondary
        case .waiting: Theme.accent
        case .idle, .other: .clear
        }
    }
}
