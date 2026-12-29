import MyTermCore
import SwiftUI

/// The commands and skills offered above the composer while one is being typed.
struct ConversationSuggestionsMenu: View {
    let model: ConversationViewModel
    let suggestions: ConversationSuggestions
    @Environment(\.conversationIsCompact) private var isCompact
    @State private var detailed: ConversationCatalogueEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch suggestions {
            case .loading:
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView().controlSize(.small)
                    message("Asking \(model.agentName) what it has loaded…")
                }
                .padding(Theme.Spacing.lg)
            case .unavailable(let reason):
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    message("\(reason) You can still type one and send it.")
                    Button("Try again") { Task { await model.loadCatalogue(refresh: true) } }
                        .buttonStyle(ConversationButtonStyle())
                }
                .padding(Theme.Spacing.lg)
            case .note(let note):
                message(note).padding(Theme.Spacing.lg)
            case .noMatch(let token):
                message("Nothing matches \(token). It will be sent as typed.").padding(Theme.Spacing.lg)
            case .entries(let entries):
                list(entries)
                footer(entries.count)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .onChange(of: label, initial: true) { _, label in
            AccessibilityNotification.Announcement(label).post()
        }
        .sheet(item: $detailed) { entry in
            ConversationCatalogueDetailSheet(entry: entry, invocation: model.shownInvocation(entry), back: { detailed = nil }) {
                detailed = nil
                model.insert(entry)
            }
        }
    }

    private var label: String {
        guard case .entries(let entries) = suggestions else { return "Suggestions" }
        return entries.count == 1 ? "1 suggestion" : "\(entries.count) suggestions"
    }

    private func message(_ text: String) -> some View {
        Text(text).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.textSecondary)
    }

    private func list(_ entries: [ConversationCatalogueEntry]) -> some View {
        let rowHeight: CGFloat = isCompact ? 56 : 30
        let height = min(CGFloat(entries.count) * rowHeight + Theme.Spacing.sm * 2, isCompact ? 224 : 270)
        return HStack(alignment: .top, spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            row(entry).id(entry.id)
                        }
                    }
                    .padding(Theme.Spacing.sm)
                }
                .onChange(of: model.selectedSuggestion?.id) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
            .frame(maxWidth: isCompact ? .infinity : 470)
            if !isCompact, let selected = model.selectedSuggestion {
                Divider()
                ScrollView {
                    ConversationCatalogueDetail(entry: selected, invocation: model.shownInvocation(selected))
                        .padding(Theme.Spacing.lg)
                }
                .frame(maxWidth: .infinity)
            }
        }
        // The detail needs room even when one row matches.
        .frame(height: isCompact ? height : max(height, 200))
    }

    private func row(_ entry: ConversationCatalogueEntry) -> some View {
        let isSelected = model.selectedSuggestion?.id == entry.id
        return HStack(spacing: Theme.Spacing.xs) {
            Button {
                model.selectSuggestion(entry)
                model.insert(entry)
            } label: {
                ConversationCatalogueRow(entry: entry, invocation: model.shownInvocation(entry),
                                         matching: model.commandQuery?.query ?? "")
            }
            .buttonStyle(.plain)
            .disabled(!entry.enabled)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            if isCompact {
                Button { detailed = entry } label: {
                    Image(systemName: "info.circle")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Details for \(model.shownInvocation(entry))")
            }
        }
        .background(isSelected ? Theme.selectedFill : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        #if os(macOS)
        .onHover { isOver in
            if isOver { model.selectSuggestion(entry) }
        }
        #endif
    }

    private func footer(_ count: Int) -> some View {
        HStack(spacing: Theme.Spacing.lg) {
            if isCompact {
                if model.canBrowseCatalogue {
                    Button("Browse all") { model.openCatalogueBrowser() }
                        .buttonStyle(ConversationButtonStyle())
                }
            } else {
                Text("↑ ↓ move")
                Text("↵ or Tab insert")
                Text("Esc close")
            }
            Spacer(minLength: 0)
            if let sent = model.selectedSuggestion.flatMap({ model.sentAs($0) }) {
                Text(sent).lineLimit(1)
            }
            Text("\(count) of \(model.currentCatalogue?.total ?? count) · \(model.agentName)")
        }
        .conversationFont(ConversationMetrics.caption)
        .foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
        .overlay(alignment: .top) { Divider() }
    }
}

/// One command or skill: its name with what was typed marked, what it does and where it is from.
struct ConversationCatalogueRow: View {
    let entry: ConversationCatalogueEntry
    let invocation: String
    var matching = ""
    @Environment(\.conversationIsCompact) private var isCompact

    var body: some View {
        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.md) {
                        name
                        Spacer(minLength: 0)
                        source
                    }
                    summary
                }
            } else {
                HStack(spacing: Theme.Spacing.md) {
                    name.layoutPriority(1)
                    summary
                    Spacer(minLength: 0)
                    source
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(maxWidth: .infinity, minHeight: isCompact ? 56 : 30, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(entry.enabled ? 1 : 0.45)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            [invocation, entry.displayDescription, ConversationWording.catalogueSource(entry)]
                .filter { !$0.isEmpty }.joined(separator: ", "))
    }

    private var name: some View {
        var text = AttributedString(invocation)
        if !matching.isEmpty, let range = text.range(of: matching, options: .caseInsensitive) {
            text[range].foregroundColor = Theme.accent
        }
        return Text(text)
            .conversationFont(ConversationMetrics.small, mono: true)
            .lineLimit(1)
    }

    private var summary: some View {
        Text(entry.displayDescription)
            .conversationFont(ConversationMetrics.small)
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
    }

    private var source: some View {
        Text(ConversationWording.catalogueSource(entry))
            .conversationFont(ConversationMetrics.caption)
            .foregroundStyle(Theme.textTertiary)
            .lineLimit(1)
    }
}

/// Everything known about one command or skill.
struct ConversationCatalogueDetail: View {
    let entry: ConversationCatalogueEntry
    let invocation: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text(invocation).conversationFont(weight: .semibold, mono: true)
                Text(entry.kind.value.capitalized)
                    .conversationFont(ConversationMetrics.caption)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .background(Theme.controlFill, in: Capsule())
                Text(ConversationWording.catalogueSource(entry))
                    .conversationFont(ConversationMetrics.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if !entry.displayDescription.isEmpty {
                Text(entry.displayDescription)
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textSecondary)
            }
            if let hint = entry.displayArgumentHint {
                Text("Arguments")
                    .conversationFont(ConversationMetrics.caption, weight: .medium)
                    .foregroundStyle(Theme.textTertiary)
                Text(hint.replacingOccurrences(of: "] [", with: "]\n["))
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.md)
                    .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            }
            if !entry.aliases.isEmpty {
                Text("Also \(entry.aliases.map { entry.trigger + $0 }.joined(separator: ", "))")
                    .conversationFont(ConversationMetrics.caption, mono: true)
                    .foregroundStyle(Theme.textTertiary)
            }
            if let path = entry.path {
                Text(path)
                    .conversationFont(ConversationMetrics.caption, mono: true)
                    .foregroundStyle(Theme.textTertiary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ConversationCatalogueDetailSheet: View {
    let entry: ConversationCatalogueEntry
    let invocation: String
    let back: () -> Void
    let insert: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            ScrollView { ConversationCatalogueDetail(entry: entry, invocation: invocation) }
            HStack {
                Button("Back", action: back).buttonStyle(ConversationButtonStyle())
                Spacer()
                Button("Insert", action: insert)
                    .buttonStyle(ConversationButtonStyle(prominent: true))
                    .disabled(!entry.enabled)
            }
        }
        .padding(Theme.Spacing.xl)
        .presentationDetents([.medium, .large])
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 320)
        #endif
    }
}
