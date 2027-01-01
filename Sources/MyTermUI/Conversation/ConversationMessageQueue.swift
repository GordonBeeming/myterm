import MyTermCore
import SwiftUI

/// What has been sent while the agent works and it has not taken up, just above the composer.
struct ConversationMessageQueue: View {
    let model: ConversationViewModel
    @ScaledMetric(relativeTo: .body) private var tallest: CGFloat = 220
    private static let unscrolled = 3

    var body: some View {
        let messages = model.messageQueue
        Group {
            if messages.count > Self.unscrolled {
                ScrollView { rows(messages) }
                    .defaultScrollAnchor(.bottom)
                    .frame(height: tallest)
            } else {
                rows(messages)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Messages waiting for \(model.agentName)")
    }

    private func rows(_ messages: [ConversationMessageEntry]) -> some View {
        VStack(alignment: .trailing, spacing: Theme.Spacing.sm) {
            ForEach(messages, id: \.id) { ConversationQueuedMessageView(model: model, message: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct ConversationQueuedMessageView: View {
    let model: ConversationViewModel
    let message: ConversationMessageEntry
    @Environment(\.conversationBubbleWidth) private var bubbleWidth

    var body: some View {
        VStack(alignment: .trailing, spacing: Theme.Spacing.xs) {
            HStack(spacing: Theme.Spacing.md) {
                if !message.images.isEmpty { ConversationMessageImages(model: model, images: message.images, size: 28) }
                let parts = ConversationFileLines.split(message.text)
                if !parts.images.isEmpty { ConversationMessageImages(model: model, images: parts.images) }
            if !parts.documents.isEmpty { ConversationMessageFiles(model: model, files: parts.documents) }
                Text(parts.text)
                    .conversationFont()
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
            }
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.sm)
            .conversationCard()
            .help(message.text)
            .contextMenu {
                Button("Copy Message") { ConversationCopy.message(message.text).write() }
            }
            HStack(spacing: Theme.Spacing.md) {
                if let label = ConversationWording.deliveryLabel(message.delivery) {
                    Text(label)
                        .conversationFont(ConversationMetrics.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
                if model.offersSteer(from: message) {
                    Button("Steer") { Task { await model.steerQueue() } }
                        .buttonStyle(ConversationButtonStyle())
                        .disabled(!model.isConnected)
                        .accessibilityHint("Puts what is queued into the work \(model.agentName) is doing now")
                }
            }
        }
        .frame(maxWidth: bubbleWidth ?? .infinity, alignment: .trailing)
    }
}
