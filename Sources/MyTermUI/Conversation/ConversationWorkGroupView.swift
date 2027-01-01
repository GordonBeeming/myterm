import MyTermCore
import SwiftUI

struct ConversationWorkGroupView: View {
    let model: ConversationViewModel
    let group: ConversationWorkGroup

    var body: some View {
        let isOpen = model.openGroups.contains(group.id)
        VStack(spacing: 0) {
            Button { model.toggleGroup(group.id) } label: {
                HStack(spacing: Theme.Spacing.md) {
                    Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                        .imageScale(.small)
                        .accessibilityHidden(true)
                    Text(ConversationWording.workSummary(group))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .conversationFont()
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(minHeight: max(32, ConversationMetrics.target))
                .background(Theme.paneHeader)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
            if isOpen {
                ForEach(group.items) { item in
                    ConversationItemView(model: model, item: item, isRunning: group.isRunning)
                }
                if group.isCurrent, let prompt = model.openPrompt(inTurn: group.turn) {
                    HStack(spacing: Theme.Spacing.md) {
                        ConversationStateDot(kind: .waiting)
                        Text(prompt.command ?? prompt.title).lineLimit(1).truncationMode(.middle)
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
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.field))
        .conversationCard(radius: Theme.Radius.field)
    }
}

private struct ConversationItemView: View {
    let model: ConversationViewModel
    let item: ConversationItemRow
    let isRunning: Bool

    var body: some View {
        let isOpen = model.openItems.contains(item.id)
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.md) {
                Button { Task { await model.toggleItem(item.id) } } label: {
                    HStack(spacing: Theme.Spacing.md) {
                        Image(systemName: symbol)
                            .foregroundStyle(item.status == .error ? Theme.danger : Theme.textSecondary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        Text(item.headline).lineLimit(1).truncationMode(.middle)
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
            .background(isOpen ? Theme.hoverFill : .clear)
            .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
            if isOpen { ConversationDetailView(model: model, item: item.id) }
        }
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

private struct ConversationDetailView: View {
    let model: ConversationViewModel
    let item: String
    private static let previewLines = 12

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            switch model.detail(for: item) {
            case nil, .loading:
                ProgressView().controlSize(.small).accessibilityLabel("Loading detail")
            case .failed(let message):
                Text(message).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
                Button("Try again") { Task { await model.loadDetail(item) } }
                    .buttonStyle(ConversationButtonStyle())
            case .loaded(let result, _):
                loaded(result)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.md)
        .background(Theme.windowGround)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    @ViewBuilder private func loaded(_ result: ConversationItemDetailResult) -> some View {
        let text = Self.text(result)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let showsAll = model.expandedDetails.contains(item) || lines.count <= Self.previewLines
        Text(text.isEmpty ? "Nothing to show."
             : showsAll ? text : lines.prefix(Self.previewLines).joined(separator: "\n"))
            .conversationFont(ConversationMetrics.small, mono: true)
            .foregroundStyle(Theme.textSecondary)
            .textSelection(.enabled)
        if !showsAll {
            Button("Load all · \(lines.count - Self.previewLines) more lines") { model.showAllDetail(item) }
                .buttonStyle(ConversationButtonStyle())
        }
        if result.truncated {
            Text("The server cut this short to fit.")
                .conversationFont(ConversationMetrics.caption)
                .foregroundStyle(Theme.textTertiary)
        }
    }

    static func text(_ result: ConversationItemDetailResult) -> String {
        [result.input.map(render), result.output.map(render), result.text]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    private static func render(_ value: ConversationJSON) -> String {
        if let string = value.stringValue { return string }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return "This detail cannot be shown." }
        return String(decoding: data, as: UTF8.self)
    }
}
