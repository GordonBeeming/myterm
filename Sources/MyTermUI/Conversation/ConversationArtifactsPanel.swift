import MyTermCore
import SwiftUI
import UniformTypeIdentifiers

/// The panel's leading edge, dragged to resize it.
struct ConversationResizeHandle: View {
    let model: ConversationViewModel
    let pane: CGFloat
    let width: CGFloat
    @State private var startWidth: CGFloat?
    @State private var isHovered = false

    var body: some View {
        Rectangle().fill(Theme.hairline)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: ConversationMetrics.resizeHandle)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .onChanged { drag in
                            let start = startWidth ?? width
                            startWidth = start
                            model.resizeArtifacts(to: start - drag.translation.width, pane: pane)
                        }
                        .onEnded { _ in startWidth = nil })
                    #if os(macOS)
                    .onHover { isOver in
                        guard isOver != isHovered else { return }
                        isHovered = isOver
                        if isOver { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .onDisappear { if isHovered { NSCursor.pop() } }
                    #endif
                    .accessibilityElement()
                    .accessibilityLabel("Artifacts panel width")
                    .accessibilityValue("\(Int(width)) points")
                    .accessibilityAdjustableAction { direction in
                        let step = direction == .increment
                            ? ConversationMetrics.sidePanelStep : -ConversationMetrics.sidePanelStep
                        model.resizeArtifacts(to: width + step, pane: pane)
                    }
            }
    }
}

struct ConversationArtifactsPanel: View {
    @Bindable var model: ConversationViewModel
    /// Command-F belongs to this panel only while its pane has the focus.
    let isPaneFocused: Bool
    @Environment(\.conversationIsCompact) private var isCompact
    @FocusState private var isSearching: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text("Artifacts")
                    .conversationFont(weight: .semibold)
                    .foregroundStyle(Theme.textStrong)
                    .accessibilityAddTraits(.isHeader)
                Text(model.artifactCountText)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .foregroundStyle(Theme.textTertiary)
                Spacer()
                Button { model.isShowingArtifacts = false } label: {
                    Image(systemName: "xmark")
                        .foregroundStyle(Theme.textSecondary)
                        .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close artifacts")
            }
            searchField
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    if model.artifacts.isEmpty {
                        Text("Links and pages from this conversation collect here.")
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if !model.artifacts.isEmpty, model.filteredArtifacts.isEmpty {
                        Text("No artifacts match")
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textSecondary)
                        Button("Clear search") { model.artifactSearch = "" }
                            .buttonStyle(ConversationButtonStyle())
                    }
                    ForEach(model.filteredArtifacts) { group in
                        Text(model.isSearchingArtifacts ? "\(group.title) · \(group.artifacts.count)" : group.title)
                            .conversationFont(ConversationMetrics.caption, weight: .medium)
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.top, Theme.Spacing.lg)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.artifacts) { artifact in
                            if artifact.kind == .file {
                                fileRow(artifact)
                            } else {
                                row(artifact)
                            }
                        }
                    }
                }
            }
        }
        .padding(Theme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(isCompact ? Theme.surface : Theme.windowGround)
        .onChange(of: model.artifactSearchFocusRequest) { isSearching = true }
        .onKeyPress(.escape) { model.escapeArtifacts() ? .handled : .ignored }
        #if os(macOS)
        // Ahead of the pane's own Escape, which interrupts the agent.
        .onExitCommand { model.escapeArtifacts() }
        #endif
    }

    private var searchField: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
            TextField("Search artifacts", text: $model.artifactSearch)
                .textFieldStyle(.plain)
                .conversationFont()
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($isSearching)
                .accessibilityLabel("Search artifacts")
                .onKeyPress(.escape) { model.escapeArtifacts() ? .handled : .ignored }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .frame(minHeight: max(28, ConversationMetrics.target))
        .conversationCard(radius: Theme.Radius.field, fill: Theme.surface)
        .background {
            if isPaneFocused {
                Button("Search artifacts") { model.focusArtifactSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
        }
    }

    private func fileRow(_ artifact: ConversationArtifact) -> some View {
        let file = ConversationFile(artifact)
        return Button {
            model.openFile?(file.path)
            if isCompact { model.isShowingArtifacts = false }
        } label: {
            HStack(spacing: Theme.Spacing.md) {
                Image(systemName: file.symbol)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(file.name)
                        .conversationFont()
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    Text(file.folder)
                        .conversationFont(ConversationMetrics.caption, mono: true)
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: ConversationMetrics.target, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.openFile == nil)
        .help(file.path)
    }

    private func row(_ artifact: ConversationArtifact) -> some View {
        let url = URL(string: artifact.url)
        let reachable = url.map(model.offersToOpen) ?? false
        return Button {
            model.open(artifact.url, fromAgent: false)
            if isCompact { model.isShowingArtifacts = false }
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(artifact.title ?? url?.host() ?? artifact.url)
                    .conversationFont()
                    .foregroundStyle(reachable ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(2)
                Text(reachable ? artifact.url : "\(artifact.url) · on the server, not reachable from this device yet")
                    .conversationFont(ConversationMetrics.caption, mono: true)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(reachable ? 1 : 2)
                    .truncationMode(.middle)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: ConversationMetrics.target, alignment: .leading)
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.xs)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!reachable)
    }
}

/// What a file artifact's row says.
struct ConversationFile: Equatable {
    var path: String
    var name: String
    var folder: String
    var symbol: String

    init(_ artifact: ConversationArtifact) {
        path = artifact.path ?? URL(string: artifact.url)?.path(percentEncoded: false) ?? artifact.url
        let url = URL(filePath: path, directoryHint: .notDirectory)
        name = artifact.name ?? url.lastPathComponent
        folder = url.deletingLastPathComponent().path(percentEncoded: false)
        symbol = Self.symbol(for: UTType(filenameExtension: url.pathExtension))
    }

    private static func symbol(for type: UTType?) -> String {
        guard let type else { return "doc" }
        let symbols: [(UTType, String)] = [
            (.image, "photo"), (.html, "globe"), (.pdf, "doc.richtext"), (.movie, "film"), (.audio, "waveform"),
            (.archive, "doc.zipper"), (.sourceCode, "chevron.left.forwardslash.chevron.right"), (.text, "doc.text"),
        ]
        return symbols.first { type.conforms(to: $0.0) }?.1 ?? "doc"
    }
}
