import MyTermCore
import SwiftUI

extension View {
    /// One row's share of the card around a work group. Rows stacked without a gap read as one
    /// card, with its corners on the first and last.
    func conversationCardSlice(top: Bool, bottom: Bool) -> some View {
        let radius = Theme.Radius.field
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: top ? radius : 0, bottomLeadingRadius: bottom ? radius : 0,
            bottomTrailingRadius: bottom ? radius : 0, topTrailingRadius: top ? radius : 0)
        return clipShape(shape).overlay {
            shape.strokeBorder(Theme.hairlineStrong, lineWidth: 1)
                // Pushed out of the row on a side that joins another, so no line is drawn there.
                .padding(.top, top ? 0 : -radius)
                .padding(.bottom, bottom ? 0 : -radius)
                .clipped()
                .allowsHitTesting(false)
        }
    }
}

struct ConversationWorkGroupHeader: View {
    let model: ConversationViewModel
    let group: String
    let summary: String
    let isOpen: Bool

    var body: some View {
        Button { model.toggleGroup(group) } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                    .imageScale(.small)
                    .accessibilityHidden(true)
                Text(summary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .conversationFont()
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, Theme.Spacing.lg)
            .frame(minHeight: max(32, ConversationMetrics.target))
            .background(Theme.paneHeader, in: RoundedRectangle(cornerRadius: Theme.Radius.field))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
    }
}

struct ConversationNeedsYouRow: View {
    let prompt: ConversationPrompt

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            ConversationStateDot(kind: .waiting)
            Text(ConversationWording.oneLine(prompt.command ?? prompt.title))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text("needs you")
        }
        .conversationFont(ConversationMetrics.small)
        .foregroundStyle(Theme.accent)
        .padding(.horizontal, Theme.Spacing.lg)
        .frame(minHeight: max(28, ConversationMetrics.target))
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

struct ConversationItemView: View {
    let model: ConversationViewModel
    let item: ConversationItemRow
    let isRunning: Bool

    var body: some View {
        let isOpen = model.openItems.contains(item.id)
        HStack(spacing: Theme.Spacing.md) {
            Button { Task { await model.toggleItem(item.id) } } label: {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: symbol)
                        .foregroundStyle(item.status == .error ? Theme.danger : Theme.textSecondary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(ConversationWording.oneLine(item.headline)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    Text(trailing)
                        .conversationFont(ConversationMetrics.small, mono: true)
                        .foregroundStyle(Theme.textTertiary)
                }
                .frame(minHeight: max(28, ConversationMetrics.target))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            if isOpen { rawSwitch }
        }
        .conversationFont()
        .foregroundStyle(Theme.textSecondary)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.leading, item.parent == nil ? 0 : Theme.Spacing.xl)
        .background(isOpen ? Theme.hoverFill : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.field))
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private var rawSwitch: some View {
        let raw = model.rawItems.contains(item.id)
        return HStack(spacing: Theme.Spacing.xs) {
            ForEach([false, true], id: \.self) { value in
                Button { Task { await model.setRaw(value, item: item.id) } } label: {
                    Text(value ? "Raw" : "Summary")
                        .conversationFont(ConversationMetrics.small)
                        .foregroundStyle(raw == value ? Theme.textPrimary : Theme.textSecondary)
                        .padding(.horizontal, Theme.Spacing.sm)
                        .frame(minHeight: ConversationMetrics.target)
                        .background(raw == value ? Theme.selectedFill : .clear,
                                    in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(raw == value ? .isSelected : [])
            }
        }
    }

    private var symbol: String {
        if item.status == .denied { return "nosign" }
        return switch item.kind {
        case .thinking: "circle"
        case .plan: "list.bullet"
        case .text: "text.alignleft"
        case .tool, .other: "terminal"
        }
    }

    private var trailing: String {
        switch item.status {
        case .error: "failed"
        case .denied: "denied"
        case nil where isRunning: "running"
        default: item.durationMs.map { ConversationWording.duration(milliseconds: $0) } ?? ""
        }
    }
}

struct ConversationDetailView: View {
    let model: ConversationViewModel
    let item: String
    let detail: ConversationDetailContent

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            switch detail.body {
            case .loading:
                ProgressView().controlSize(.small).accessibilityLabel("Loading detail")
            case .failed(let message):
                Text(message).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
                Button("Try again") { Task { await model.loadDetail(item) } }
                    .buttonStyle(ConversationButtonStyle())
            case .text(let text):
                Text(text)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
            }
            if let more = detail.more {
                Button(more) { model.showAllDetail(item) }
                    .buttonStyle(ConversationButtonStyle())
            }
            if detail.isCutByServer {
                Text("The server cut this short to fit.")
                    .conversationFont(ConversationMetrics.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .background(Theme.windowGround)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}
