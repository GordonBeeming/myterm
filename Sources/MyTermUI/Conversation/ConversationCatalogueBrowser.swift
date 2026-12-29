import MyTermCore
import SwiftUI

/// Every command and skill the agent has loaded, with search and filters.
struct ConversationCatalogueBrowser: View {
    @Bindable var model: ConversationViewModel
    let isCompact: Bool
    @FocusState private var isSearching: Bool
    @State private var detailed: ConversationCatalogueEntry?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let catalogue = model.currentCatalogue, catalogue.state == .ready {
                content
            } else {
                unready.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .environment(\.conversationIsCompact, isCompact)
        .background(Theme.surface)
        #if os(macOS)
        .frame(minWidth: isCompact ? 380 : 820, minHeight: 540)
        .onAppear { isSearching = true }
        #endif
        .onChange(of: model.wantedCatalogue, initial: true) { _, key in
            if key != nil { Task { await model.loadCatalogue() } }
        }
        .sheet(item: $detailed) { entry in
            ConversationCatalogueDetailSheet(entry: entry, invocation: model.shownInvocation(entry), back: { detailed = nil }) {
                detailed = nil
                model.insert(entry)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text("Commands and skills")
                    .conversationFont(weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Refresh") { Task { await model.loadCatalogue(refresh: true) } }
                    .buttonStyle(ConversationButtonStyle())
                Button("Close") { model.isShowingCatalogueBrowser = false }
                    .buttonStyle(ConversationButtonStyle())
            }
            TextField("Name or description", text: $model.catalogueSearch)
                .textFieldStyle(.plain)
                .conversationFont()
                .focused($isSearching)
                .padding(.horizontal, Theme.Spacing.lg)
                .frame(minHeight: ConversationMetrics.target)
                .conversationCard(radius: Theme.Radius.field)
                .accessibilityLabel("Search commands and skills")
                .onKeyPress(.upArrow) { model.moveBrowserSelection(-1); return .handled }
                .onKeyPress(.downArrow) { model.moveBrowserSelection(1); return .handled }
                .onKeyPress(keys: [.return, .tab]) { _ in model.insertBrowserSelection(); return .handled }
                .onKeyPress(.escape) { model.isShowingCatalogueBrowser = false; return .handled }
            if isCompact { compactFilters }
        }
        .padding(Theme.Spacing.lg)
    }

    @ViewBuilder private var unready: some View {
        if let catalogue = model.currentCatalogue, catalogue.state != .loading {
            retry(catalogue.message ?? "\(model.agentName) could not list its commands.")
        } else if let failure = model.catalogueFailure {
            retry(failure)
        } else {
            ProgressView("Asking \(model.agentName) what it has loaded…")
        }
    }

    private func retry(_ reason: String) -> some View {
        VStack(spacing: Theme.Spacing.md) {
            Text(reason).conversationFont().foregroundStyle(Theme.textSecondary)
            Button("Try again") { Task { await model.loadCatalogue(refresh: true) } }
                .buttonStyle(ConversationButtonStyle())
        }
        .padding(Theme.Spacing.xl)
    }

    private var content: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 0) {
                if !isCompact {
                    filters.frame(width: 190)
                    Divider()
                }
                list
                if !isCompact, let selected = model.selectedBrowserEntry {
                    Divider()
                    VStack(alignment: .trailing, spacing: Theme.Spacing.md) {
                        ScrollView {
                            ConversationCatalogueDetail(entry: selected, invocation: model.shownInvocation(selected))
                        }
                        Button("Insert into message") { model.insert(selected) }
                            .buttonStyle(ConversationButtonStyle(prominent: true))
                            .disabled(!selected.enabled)
                    }
                    .padding(Theme.Spacing.lg)
                    .frame(width: 280)
                }
            }
            Divider()
            footer
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.browserEntries) { entry in
                        row(entry).id(entry.id)
                    }
                    if model.browserEntries.isEmpty {
                        Text("Nothing matches.")
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textSecondary)
                            .padding(Theme.Spacing.xl)
                    }
                }
                .padding(Theme.Spacing.sm)
            }
            .onChange(of: model.browserSelection) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func row(_ entry: ConversationCatalogueEntry) -> some View {
        let isSelected = model.selectedBrowserEntry?.id == entry.id
        return HStack(spacing: Theme.Spacing.xs) {
            Button {
                // A tap inserts on a phone, where the info button shows the detail.
                if isCompact { model.insert(entry) } else { model.browserSelection = entry.id }
            } label: {
                ConversationCatalogueRow(entry: entry, invocation: model.shownInvocation(entry),
                                         matching: model.catalogueSearch)
            }
            .buttonStyle(.plain)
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
        .background(isSelected && !isCompact ? Theme.selectedFill : .clear,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.control))
    }

    private var filters: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                heading("Kind")
                ForEach(Self.kinds, id: \.title) { kind in
                    filter(kind.title, count: model.catalogueCount(kind: kind.value),
                           isOn: model.catalogueKind == kind.value) { model.catalogueKind = kind.value }
                }
                heading("From")
                ForEach(model.catalogueSources, id: \.source) { item in
                    filter(item.source.title, count: item.count, isOn: model.catalogueSource == item.source) {
                        model.catalogueSource = model.catalogueSource == item.source ? nil : item.source
                    }
                }
            }
            .padding(Theme.Spacing.sm)
        }
    }

    private var compactFilters: some View {
        HStack(spacing: Theme.Spacing.md) {
            Picker("Kind", selection: $model.catalogueKind) {
                ForEach(Self.kinds, id: \.title) { kind in
                    Text("\(kind.title) (\(model.catalogueCount(kind: kind.value)))").tag(kind.value)
                }
            }
            Picker("From", selection: $model.catalogueSource) {
                Text("Anywhere").tag(ConversationSourceFilter?.none)
                ForEach(model.catalogueSources, id: \.source) { item in
                    Text("\(item.source.title) (\(item.count))").tag(ConversationSourceFilter?.some(item.source))
                }
            }
        }
        .pickerStyle(.menu)
    }

    private static let kinds: [(title: String, value: ConversationCatalogueEntryKind?)] = [
        ("Everything", nil), ("Commands", .command), ("Skills", .skill),
    ]

    private func heading(_ title: String) -> some View {
        Text(title)
            .conversationFont(ConversationMetrics.caption, weight: .medium)
            .foregroundStyle(Theme.textTertiary)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.top, Theme.Spacing.md)
            .accessibilityAddTraits(.isHeader)
    }

    private func filter(_ title: String, count: Int, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).lineLimit(1)
                Spacer(minLength: 0)
                Text("\(count)").foregroundStyle(Theme.textTertiary)
            }
            .conversationFont(ConversationMetrics.small)
            .padding(.horizontal, Theme.Spacing.md)
            .frame(minHeight: ConversationMetrics.target)
            .background(isOn ? Theme.selectedFill : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private var footer: some View {
        let entries = model.currentCatalogue?.entries ?? []
        let off = entries.filter { !$0.enabled }.count
        return HStack(spacing: Theme.Spacing.lg) {
            if !isCompact {
                Text("↑ ↓ move")
                Text("↵ or Tab insert")
                Text("Esc close")
            }
            Spacer(minLength: 0)
            if let sent = model.selectedBrowserEntry.flatMap({ model.sentAs($0) }) {
                Text(sent).lineLimit(1)
            }
            Text("\(entries.count) loaded" + (off > 0 ? " · \(off) off" : ""))
        }
        .conversationFont(ConversationMetrics.caption)
        .foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
    }
}
