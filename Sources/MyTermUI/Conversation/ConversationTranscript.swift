import MyTermCore
import SwiftUI

struct ConversationTranscript: View {
    let model: ConversationViewModel
    @AppStorage(ConversationTimes.settingKey) private var showsTimes = false
    @State private var details = ConversationDetailTexts()
    @State private var scroll = ConversationScrollReporter()
    @State private var reading = ConversationReadingPlace()
    private static let bottom = "conversation-bottom"
    /// How close to the top, in heights of the view, the part before it is asked for.
    private static let loadsWithin: CGFloat = 2
    private static let space = "conversation-scroll"

    var body: some View {
        let rows = rows
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        if model.hasEarlier { ConversationEarlierRow(model: model) }
                        LazyVStack(spacing: Theme.Spacing.lg) {
                            ForEach(ConversationTranscriptRow.byEntry(rows), id: \.place) { entry in
                                let place = ConversationPlaceNoting(reading: reading, place: entry.place, space: Self.space)
                                if case .group = entry.first?.part {
                                    // Its own stack, so the height of a row not built yet is judged
                                    // by the rows of this group and not by whole messages. A bad
                                    // judgement throws someone scrolling up back to the end.
                                    LazyVStack(spacing: 0) {
                                        ForEach(entry) { timed($0) }
                                    }
                                    .modifier(place)
                                } else {
                                    ForEach(entry) { timed($0) }.modifier(place)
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
                            let position = scroll.report.report(
                                .init(offset: -frame.minY, contentHeight: frame.height),
                                viewportHeight: viewport.size.height, rows: rows.count)
                            model.scrollChanged(offset: position.offset, contentHeight: position.contentHeight,
                                                viewportHeight: viewport.size.height)
                            scroll.offset = -frame.minY
                            if model.hasEarlier, !scroll.isChecking {
                                scroll.isChecking = true
                                // Once the position has settled: what was just put in front moves it.
                                Task {
                                    scroll.isChecking = false
                                    if scroll.offset < Self.loadsWithin * viewport.size.height { model.loadEarlier() }
                                }
                            }
                            if model.isPinnedToBottom, frame.maxY - viewport.size.height > 2 {
                                proxy.scrollTo(Self.bottom, anchor: .bottom)
                            }
                        }
                    })
                }
                .coordinateSpace(name: Self.space)
                .defaultScrollAnchor(.bottom)
                // Opened anew when the earlier parts are let go: a lazy stack that suddenly gets much
                // shorter can be left at its end with none of its rows built.
                .id(model.timeline?.beginnings)
                #if os(macOS)
                .background(ConversationSidewaysScroll { showsTimes = $0 })
                #endif
                // A taller composer shrinks the viewport without moving the content.
                .onChange(of: viewport.size.height) {
                    if model.isPinnedToBottom { proxy.scrollTo(Self.bottom, anchor: .bottom) }
                }
                .onChange(of: model.timeline?.firstSequence) {
                    guard !model.isPinnedToBottom,
                          let anchor = reading.anchor(viewportHeight: viewport.size.height) else { return }
                    proxy.scrollTo(anchor.place, anchor: anchor.point)
                }
                .onChange(of: model.timeline?.beginnings) { model.closeDetailsLetGo() }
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

    private func timed(_ row: ConversationTranscriptRow) -> some View {
        ConversationTimedRow(time: row.time, showsTime: showsTimes, place: .of(row)) {
            ConversationRowView(model: model, row: row)
        }
    }

    private var rows: [ConversationTranscriptRow] {
        details.keep(only: model.openItems)
        return ConversationTranscriptRow.rows(
            model.transcript, time: model.time(of:), openGroups: model.openGroups, openItems: model.openItems,
            prompt: model.openPrompt(inTurn:)
        ) { item in
            ConversationDetailContent.of(model.detail(for: item), showsAll: model.expandedDetails.contains(item)) {
                details.text(for: item, $0)
            }
        }
    }
}

/// Above the first message while the conversation goes further back. Its height is the same whatever
/// it says, so that nothing below it moves.
private struct ConversationEarlierRow: View {
    let model: ConversationViewModel

    var body: some View {
        HStack(spacing: Theme.Spacing.sm) {
            if let problem = model.earlierProblem {
                Text("Earlier messages could not be loaded. \(problem)")
                    .lineLimit(1)
                    .help(problem)
                Button("Try again") { model.loadEarlier() }.buttonStyle(ConversationButtonStyle())
            } else if model.isLoadingEarlier {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Loading earlier messages…")
            } else {
                // Asked for without a press when it can be: not while there is no connection.
                Button("Load earlier messages") { model.loadEarlier() }.buttonStyle(ConversationButtonStyle())
            }
        }
        .conversationFont(ConversationMetrics.small)
        .foregroundStyle(Theme.textSecondary)
        .frame(maxWidth: .infinity)
        .frame(height: ConversationMetrics.target + 2 * Theme.Spacing.md)
        .accessibilityElement(children: .combine)
    }
}

private struct ConversationRowView: View {
    let model: ConversationViewModel
    let row: ConversationTranscriptRow

    var body: some View {
        switch row.part {
        case .entry(let entry): ConversationEntryView(model: model, entry: entry)
        case .group(let group, let summary, let isOpen):
            card { ConversationWorkGroupHeader(model: model, group: group, summary: summary, isOpen: isOpen) }
        case .item(let item, let isRunning, let detail):
            card {
                VStack(spacing: 0) {
                    ConversationItemView(model: model, item: item, isRunning: isRunning)
                    if let detail { ConversationDetailView(model: model, item: item.id, detail: detail) }
                }
            }
        case .needsYou(let prompt):
            card { ConversationNeedsYouRow(prompt: prompt) }
        }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        content().conversationCardSlice(top: row.startsEntry, bottom: row.endsEntry)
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
        // A group is drawn row by row, from `ConversationTranscriptRow`.
        case .work: EmptyView()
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
