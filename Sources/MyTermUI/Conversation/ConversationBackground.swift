import MyTermCore
import SwiftUI

/// How much the agent has running beside its turns, opening to what each of them is.
struct ConversationBackgroundButton: View {
    let tasks: [ConversationBackgroundTask]
    @State private var isShowingTasks = false

    var body: some View {
        Button { isShowingTasks.toggle() } label: {
            HStack(spacing: Theme.Spacing.xs) {
                Text(ConversationWording.backgroundCount(tasks))
                Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
            }
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, Theme.Spacing.sm)
            .frame(minHeight: ConversationMetrics.target)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("What is running in the background")
        .accessibilityHint("Shows what is running")
        .popover(isPresented: $isShowingTasks, arrowEdge: .top) {
            ConversationBackgroundList(tasks: tasks).presentationCompactAdaptation(.popover)
        }
    }
}

struct ConversationBackgroundList: View {
    let tasks: [ConversationBackgroundTask]
    private static let unscrolled = 6

    var body: some View {
        if tasks.count > Self.unscrolled {
            ScrollView { rows }.frame(width: 340, height: 300)
        } else {
            rows.frame(width: 340)
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            ForEach(tasks) { row($0) }
        }
        .padding(Theme.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ task: ConversationBackgroundTask) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
            Image(systemName: icon(task.kind))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(ConversationWording.backgroundTitle(task))
                    .conversationFont()
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
                if !task.title.isEmpty {
                    Text(ConversationWording.backgroundKind(task.kind))
                        .conversationFont(ConversationMetrics.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
            Spacer(minLength: 0)
            if let start = task.startDate {
                Text(start, style: .timer)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize()
            }
        }
        .help(task.title)
        .accessibilityElement(children: .combine)
    }

    private func icon(_ kind: ConversationBackgroundKind) -> String {
        switch kind {
        case .command: "terminal"
        case .agent: "person.2"
        case .other: "gearshape"
        }
    }
}
