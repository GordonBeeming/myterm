import MyTermCore
import SwiftUI

struct ConversationTranscript: View {
    let model: ConversationViewModel
    @AppStorage(ConversationTimes.settingKey) private var showsTimes = false
    private static let bottom = "conversation-bottom"
    private static let space = "conversation-scroll"

    var body: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        LazyVStack(spacing: Theme.Spacing.lg) {
                            ForEach(model.transcript) { entry in
                                ConversationTimedRow(time: model.time(of: entry), showsTime: showsTimes) {
                                    ConversationEntryView(model: model, entry: entry)
                                }
                            }
                        }
                        .frame(maxWidth: model.columnWidth)
                        .padding(Theme.Spacing.xl)
                        .frame(maxWidth: .infinity)
                        Color.clear.frame(height: 1).id(Self.bottom)
                    }
                    .background(GeometryReader { content in
                        Color.clear.onChange(of: content.frame(in: .named(Self.space)), initial: true) { _, frame in
                            model.scrollChanged(offset: -frame.minY, contentHeight: frame.height,
                                                viewportHeight: viewport.size.height)
                            if model.isPinnedToBottom, frame.maxY - viewport.size.height > 2 {
                                proxy.scrollTo(Self.bottom, anchor: .bottom)
                            }
                        }
                    })
                }
                .coordinateSpace(name: Self.space)
                .defaultScrollAnchor(.bottom)
                #if os(macOS)
                .background(ConversationSidewaysScroll { showsTimes = $0 })
                #endif
                // A taller composer shrinks the viewport without moving the content.
                .onChange(of: viewport.size.height) {
                    if model.isPinnedToBottom { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                }
                .overlay(alignment: .bottom) {
                    if !model.isPinnedToBottom {
                        Button {
                            model.jumpToLatest()
                            proxy.scrollTo(Self.bottom, anchor: .bottom)
                        } label: {
                            Label("Jump to latest", systemImage: "arrow.down")
                        }
                        .buttonStyle(ConversationButtonStyle())
                        .background(Theme.surfaceRaised, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        .padding(Theme.Spacing.md)
                    }
                }
            }
        }
    }
}

private struct ConversationEntryView: View {
    let model: ConversationViewModel
    let entry: ConversationEntry

    var body: some View {
        switch entry {
        case .userMessage(let message) where message.isFromMyTerm:
            ConversationMyTermNote(model: model, message: message)
        case .userMessage(let message): ConversationMessageView(model: model, message: message)
        case .work(let group): ConversationWorkGroupView(model: model, group: group)
        case .answer(let answer): ConversationAnswerView(answer: answer, linksFiles: model.openFile != nil)
        case .prompt(let prompt): ConversationPromptCard(model: model, entry: prompt)
        case .openedPage(let request): ConversationOpenedPageCard(model: model, request: request)
        case .settingsNote(let note): ConversationNote(text: ConversationWording.settingsNote(note))
        case .error(let error):
            Text(error.failure.message)
                .conversationFont()
                .foregroundStyle(Theme.danger)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.Spacing.lg)
                .conversationCard(border: Theme.danger)
        }
    }
}

private struct ConversationNote: View {
    let text: String

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
            Text(text)
                .conversationFont(ConversationMetrics.small)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .layoutPriority(1)
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }
}

private struct ConversationMyTermNote: View {
    let model: ConversationViewModel
    let message: ConversationMessageEntry

    var body: some View {
        let isOpen = model.openNotes.contains(message.id)
        VStack(spacing: Theme.Spacing.xs) {
            Button { model.toggleNote(message.id) } label: {
                HStack(spacing: Theme.Spacing.sm) {
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                    HStack(spacing: Theme.Spacing.xs) {
                        Text(ConversationWording.myTermNoteTitle(message.delivery))
                            .multilineTextAlignment(.center)
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    }
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textSecondary)
                    .layoutPriority(1)
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                }
                .frame(minHeight: ConversationMetrics.target)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ConversationWording.myTermNoteTitle(message.delivery))
            .accessibilityValue(isOpen ? "expanded" : "collapsed")
            if isOpen {
                Text(message.text)
                    .conversationFont(ConversationMetrics.small)
                    .foregroundStyle(Theme.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct ConversationMessageView: View {
    let model: ConversationViewModel
    let message: ConversationMessageEntry
    @State private var isHovered = false
    @Environment(\.conversationBubbleWidth) private var bubbleWidth
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    var body: some View {
        VStack(alignment: .trailing, spacing: Theme.Spacing.xs) {
            if let author = message.author, !model.isOwn(author) {
                Text(ConversationWording.authorLabel(author))
                    .conversationFont(ConversationMetrics.caption)
                    .foregroundStyle(Theme.textTertiary)
            }
            if !message.images.isEmpty { ConversationMessageImages(model: model, images: message.images) }
            let parts = ConversationFileLines.split(message.text)
            if !parts.images.isEmpty { ConversationMessageImages(model: model, images: parts.images) }
            if !parts.documents.isEmpty { ConversationMessageFiles(model: model, files: parts.documents) }
            ConversationSelectableText(text: ConversationAttributedText(scale: scale).plain(parts.text),
                                       source: .message(parts.text), hugs: true)
                .padding(.horizontal, Theme.Spacing.lg)
                .padding(.vertical, Theme.Spacing.md)
                .conversationCard(fill: message.delivery == .delivered ? Theme.surfaceRaised : .clear,
                                  border: border)
                .contextMenu {
                    Button("Copy Message") { ConversationCopy.message(message.text).write() }
                }
                .accessibilityAction(named: "Copy message") { ConversationCopy.message(message.text).write() }
            #if os(macOS)
            ConversationCopyButton(label: "Copy message", copy: { .message(message.text) }, isOverBlock: isHovered)
            #endif
            if let label = ConversationWording.deliveryLabel(message.delivery) {
                Text(label)
                    .conversationFont(ConversationMetrics.caption)
                    .foregroundStyle(failed ? Theme.danger : Theme.textTertiary)
                if failed, model.imageFiles == nil, !message.images.isEmpty {
                    Text("Its images can only be sent again from the Mac.")
                        .conversationFont(ConversationMetrics.caption)
                        .foregroundStyle(Theme.textTertiary)
                } else if failed {
                    Button("Send again…") { model.reuse(message) }
                        .buttonStyle(ConversationButtonStyle())
                        .accessibilityHint("Puts the message back in the composer")
                }
            }
        }
        .onHover { isHovered = $0 }
        .frame(maxWidth: bubbleWidth ?? .infinity, alignment: .trailing)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, Theme.Spacing.section)
    }

    private var failed: Bool { message.delivery == .undelivered || message.delivery == .uncertain }

    private var border: Color {
        if failed { return Theme.danger }
        return message.delivery == .delivered ? Theme.hairline : Theme.hairlineStrong
    }
}

private struct ConversationOpenedPageCard: View {
    let model: ConversationViewModel
    let request: ConversationOpenRequest

    var body: some View {
        let url = URL(string: request.url)
        let reachable = url.map(model.offersToOpen) ?? false
        HStack(spacing: Theme.Spacing.lg) {
            Image(systemName: "macwindow").foregroundStyle(Theme.textSecondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text("\(model.agentName) opened a page for you").conversationFont(weight: .medium)
                Text(request.url)
                    .conversationFont(ConversationMetrics.small, mono: true)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !reachable {
                    Text("It's on \(model.serverName). Opening pages from the server isn't available on this device yet.")
                        .conversationFont(ConversationMetrics.small)
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if reachable {
                Button("Open") { model.open(request.url, fromAgent: false) }
                    .buttonStyle(ConversationButtonStyle())
            }
        }
        .padding(Theme.Spacing.lg)
        .conversationCard()
    }
}
