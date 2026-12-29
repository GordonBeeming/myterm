import MyTermCore
import SwiftUI
import UniformTypeIdentifiers

struct ConversationArtifactsPanel: View {
    let model: ConversationViewModel
    @Environment(\.conversationIsCompact) private var isCompact

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            HStack(spacing: Theme.Spacing.md) {
                Text("Artifacts")
                    .conversationFont(weight: .semibold)
                    .foregroundStyle(Theme.textStrong)
                    .accessibilityAddTraits(.isHeader)
                Text("\(model.artifactCount)")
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
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    if model.artifacts.isEmpty {
                        Text("Links and pages from this conversation collect here.")
                            .conversationFont(ConversationMetrics.small)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(model.artifacts) { group in
                        Text(group.title)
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
        let reachable = url.map(model.canOpen) ?? false
        return Button {
            model.open(artifact.url, fromAgent: false)
            if isCompact { model.isShowingArtifacts = false }
        } label: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(artifact.title ?? url?.host() ?? artifact.url)
                    .conversationFont()
                    .foregroundStyle(reachable ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(2)
                Text(reachable ? artifact.url : "\(artifact.url) · only reachable from your Mac")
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
