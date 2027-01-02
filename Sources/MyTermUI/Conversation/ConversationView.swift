import MyTermCore
import SwiftUI

/// A conversation pane: transcript, state, composer, status and artifacts.
/// Under 500 points it is a single column with sheets.
public struct ConversationView: View {
    @Bindable private var model: ConversationViewModel

    private let isPaneFocused: Bool
    private let onFocus: () -> Void

    /// - Parameters:
    ///   - isPaneFocused: whether the host's focused pane is this one; the composer follows it.
    ///   - onFocus: the person put the cursor in this pane's composer.
    public init(model: ConversationViewModel, isPaneFocused: Bool = true, onFocus: @escaping () -> Void = {}) {
        self.model = model
        self.isPaneFocused = isPaneFocused
        self.onFocus = onFocus
    }

    public var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < ConversationMetrics.compactWidth
            let showsPanel = !compact && model.isShowingArtifacts
            let panelWidth = model.artifactsPanelWidth(pane: geometry.size.width)
            HStack(spacing: 0) {
                column
                    .environment(\.conversationBubbleWidth, compact ? nil : model.bubbleWidth(
                        pane: geometry.size.width - (showsPanel ? panelWidth + 1 : 0)))
                if showsPanel {
                    ConversationResizeHandle(model: model, pane: geometry.size.width, width: panelWidth)
                        .zIndex(1)
                    ConversationArtifactsPanel(model: model, isPaneFocused: isPaneFocused)
                        .frame(width: panelWidth)
                }
            }
            .sheet(isPresented: compactArtifacts(compact)) {
                ConversationArtifactsPanel(model: model, isPaneFocused: isPaneFocused)
                    .environment(\.conversationIsCompact, true)
                    .presentationDetents([.medium, .large])
                    #if os(macOS)
                    .frame(minWidth: 320, minHeight: 360)
                    #endif
            }
            .environment(\.conversationIsCompact, compact)
        }
        .background(Theme.paneGround)
        .foregroundStyle(Theme.textPrimary)
        .environment(\.openURL, OpenURLAction { url in
            model.open(url, fromAgent: false)
            return .handled
        })
        #if os(macOS)
        .onExitCommand { Task { await model.interrupt() } }
        #endif
        .task { await model.activate() }
        .onChange(of: model.isConnected) { _, connected in
            if connected { Task { await model.ensureOptions() } }
        }
        .onChange(of: model.optionsKey) { Task { await model.ensureOptions() } }
        .onChange(of: isPaneFocused) { _, focused in
            if focused { Task { await model.loadOptions() } }
        }
        .onChange(of: model.openRequestIDs) { model.syncAgentPages() }
        .onChange(of: model.staleOpenItems) { Task { await model.refetchStaleDetails() } }
        .onChange(of: model.isLive, initial: true) { model.syncAgentPages() }
        .onChange(of: model.isWorking, initial: true) { model.noteWorking() }
        .onChange(of: announcement) { _, text in
            if let text { AccessibilityNotification.Announcement(text).post() }
        }
    }

    /// The state line's words, spoken as they change. A working headline is left to be read, not
    /// announced on every step.
    private var announcement: String? {
        switch model.stateLine {
        case .connection(let text): text
        case .state(let state): ConversationWording.stateDescription(.init(
            kind: state.kind, waitingFor: state.waitingFor,
            headline: state.couldNotResume ? state.headline : nil, background: state.background))
        case nil: nil
        }
    }

    private var bottomRow: some View {
        HStack(spacing: Theme.Spacing.md) {
            if let status = model.status {
                ConversationStatusStrip(status: status, origin: model.originFolder, folder: model.workingFolder,
                                        openTerminal: model.openTerminalInFolder)
            } else {
                Spacer(minLength: 0)
            }
            if !model.entries.isEmpty { ConversationTimesButton() }
            if model.artifactCount > 0 {
                Button {
                    model.isShowingArtifacts.toggle()
                } label: {
                    HStack(spacing: Theme.Spacing.xs) {
                        Image(systemName: "link")
                        Text("\(model.artifactCount)").conversationFont(ConversationMetrics.small, mono: true)
                    }
                    .foregroundStyle(Theme.textSecondary)
                    .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(ConversationStatusStrip.artifactsHelp)
                .accessibilityLabel(ConversationStatusStrip.artifactsHelp)
                .accessibilityValue("\(model.artifactCount)")
            }
        }
    }

    private func compactArtifacts(_ compact: Bool) -> Binding<Bool> {
        Binding(get: { compact && model.isShowingArtifacts }, set: { model.isShowingArtifacts = $0 })
    }

    private var column: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: Theme.Spacing.md) {
                // An empty pane says this in place of the transcript.
                if let problem = model.catchUpProblem, !model.entries.isEmpty {
                    ConversationErrorBanner(message: "This conversation may be out of date. \(problem)",
                                            retry: { model.retryCatchUp() })
                }
                // The new-conversation pane says this itself.
                if let error = model.optionsError, model.conversationID != nil, model.choicesAreOpen {
                    ConversationErrorBanner(message: "Can't send until the choices load. \(error)",
                                            retry: { Task { await model.loadOptions() } })
                }
                if let error = model.actionError {
                    ConversationErrorBanner(message: error, dismiss: { model.dismissError() })
                }
                if !model.messageQueue.isEmpty { ConversationMessageQueue(model: model) }
                ConversationComposer(model: model, isPaneFocused: isPaneFocused, onFocus: onFocus)
                if model.status != nil || model.artifactCount > 0 || !model.entries.isEmpty {
                    bottomRow
                }
            }
            .frame(maxWidth: model.columnWidth)
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.lg)
        }
    }

    @ViewBuilder private var content: some View {
        if model.needsServerUpdate {
            ConversationNotice(
                title: "\(model.serverName) can't run conversations yet",
                message: "Its MyTerm server is older than conversations. Update or restart the server, "
                    + "then turn this on again. Your terminals keep running either way."
            ) {
                if let check = model.checkForServerUpdate {
                    Button("Check for a server update", action: check).buttonStyle(ConversationButtonStyle())
                }
            }
        } else if let agent = model.unavailableAgent, model.entries.isEmpty {
            ConversationNotice(
                title: "\(ConversationWording.agentName(agent.agent)) isn't ready on \(model.serverName)",
                message: agent.problem ?? "Install it and sign in on \(model.serverName), then check again."
            ) {
                HStack {
                    if let openTerminal = model.openTerminal {
                        Button("Open a terminal", action: openTerminal)
                            .buttonStyle(ConversationButtonStyle(prominent: true))
                    }
                    Button("Check again") { Task { await model.loadOptions() } }
                        .buttonStyle(ConversationButtonStyle())
                }
            }
        } else if let problem = model.catchUpProblem, model.entries.isEmpty {
            ConversationNotice(title: "This conversation could not be loaded", message: problem) {
                Button("Try again") { model.retryCatchUp() }.buttonStyle(ConversationButtonStyle())
            }
        } else if model.conversationID == nil {
            ConversationNewContent(model: model)
        } else if model.entries.isEmpty {
            if let problem = model.earlierProblem {
                ConversationNotice(title: "This conversation could not be loaded", message: problem) {
                    Button("Try again") { model.loadEarlier() }.buttonStyle(ConversationButtonStyle())
                }
            } else if model.isLive, !model.hasEarlier {
                ConversationNotice(
                    title: "Ask \(model.agentName) about \(ConversationWording.folderName(model.summary?.folder ?? model.baseFolder))",
                    message: "It works on \(model.serverName). You'll see what it's doing as a headline, "
                        + "and can open any step for the detail."
                ) { EmptyView() }
            } else {
                ProgressView("Loading conversation…")
                    .conversationFont()
                    .foregroundStyle(Theme.textSecondary)
                    // The newest part can be all one piece of work, which shows with its beginning.
                    .onChange(of: model.isLive, initial: true) { if model.isLive { model.loadEarlier() } }
            }
        } else {
            ConversationTranscript(model: model)
        }
    }
}

/// Beside the settings summary its detail is cut to fit; clicked, it moves to its own row in full.
struct ConversationStateLineView: View {
    let model: ConversationViewModel
    let isExpanded: Bool
    @State private var shownWidth: CGFloat = 0
    @State private var fullWidth: CGFloat = 0

    var body: some View {
        HStack(alignment: isExpanded ? .firstTextBaseline : .center, spacing: Theme.Spacing.sm) {
            words
            // Outside the words, whose spoken label stands for everything inside them.
            timer
            if !model.state.background.isEmpty { ConversationBackgroundButton(tasks: model.state.background) }
            if isExpanded { Spacer(minLength: 0) }
        }
    }

    @ViewBuilder private var words: some View {
        if model.canToggleStateLine {
            Button { model.toggleStateLine() } label: { row.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(model.stateLineText ?? "")
                .modifier(ConversationLinkPointer())
                .accessibilityLabel(model.stateLineText ?? "")
                .accessibilityHint("Show full status")
                .accessibilityValue(isExpanded ? "expanded" : "collapsed")
        } else {
            row
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(model.stateLineText ?? "")
        }
    }

    @ViewBuilder private var timer: some View {
        if case .state(let state) = model.stateLine, state.kind == .working, let workingSince = model.workingSince {
            Text(workingSince, style: .timer)
                .conversationFont(ConversationMetrics.small, mono: true)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .fixedSize()
        }
    }

    private var row: some View {
        HStack(alignment: isExpanded ? .firstTextBaseline : .center, spacing: Theme.Spacing.sm) {
            if let line = model.stateLine, let parts = model.stateLineParts {
                switch line {
                case .connection: ConversationStateDot(kind: .idle)
                case .state(let state): ConversationStateDot(kind: ConversationWording.shownKind(state))
                }
                if let title = parts.title {
                    Text(title).foregroundStyle(color(line)).lineLimit(1).fixedSize()
                }
                if let detail = parts.detail {
                    detailText(parts.title == nil ? detail : "· \(detail)", color: color(line))
                }
            }
        }
        .conversationFont(ConversationMetrics.small)
        .frame(minHeight: ConversationMetrics.target)
    }

    @ViewBuilder private func detailText(_ detail: String, color: Color) -> some View {
        if isExpanded {
            Text(detail).foregroundStyle(color).lineLimit(3).fixedSize(horizontal: false, vertical: true)
        } else {
            Text(detail)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .onGeometryChange(for: CGFloat.self, of: \.size.width) { shownWidth = $0 }
                // The same words at their own width, to tell whether these were cut.
                .background(alignment: .leading) {
                    Text(detail)
                        .lineLimit(1)
                        .fixedSize()
                        .hidden()
                        .accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self, of: \.size.width) { fullWidth = $0 }
                }
                .onChange(of: Measure(text: model.stateLineText, shown: shownWidth, full: fullWidth),
                          initial: true) { _, measure in
                    guard let text = measure.text, measure.shown > 0, measure.full > 0 else { return }
                    model.stateLineMeasured(text, isTruncated: measure.full > measure.shown + 0.5)
                }
        }
    }

    private struct Measure: Equatable {
        var text: String?
        var shown: CGFloat
        var full: CGFloat
    }

    private func color(_ line: ConversationStateLine) -> Color {
        if case .state(let state) = line, state.needsPerson { return Theme.accent }
        return Theme.textSecondary
    }
}

private struct ConversationLinkPointer: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        if #available(macOS 15.0, *) {
            content.pointerStyle(.link)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

struct ConversationNotice<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                Text(title)
                    .conversationFont(ConversationMetrics.body + 3, weight: .semibold)
                    .foregroundStyle(Theme.textStrong)
                    .accessibilityAddTraits(.isHeader)
                Text(message).conversationFont().foregroundStyle(Theme.textSecondary)
                actions
            }
            .frame(maxWidth: ConversationMetrics.column, alignment: .leading)
            .padding(Theme.Spacing.xxl)
            .frame(maxWidth: .infinity)
        }
    }
}

struct ConversationErrorBanner: View {
    let message: String
    var retry: (() -> Void)?
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
            Text(message)
                .conversationFont(ConversationMetrics.small)
                .foregroundStyle(Theme.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            if let retry {
                Button("Try again", action: retry).buttonStyle(ConversationButtonStyle())
            }
            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .frame(minWidth: ConversationMetrics.target, minHeight: ConversationMetrics.target)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .conversationCard(radius: Theme.Radius.control, border: Theme.danger)
    }
}

/// The empty pane before the first message, with the conversations already on the server.
private struct ConversationNewContent: View {
    let model: ConversationViewModel

    var body: some View {
        let running = model.openableConversations
        ConversationNotice(
            title: "What should \(model.agentName) work on?",
            message: "Choose the agent, model and permissions from the label above the message box. "
                + "The agent and profile are fixed once you send."
        ) {
            if let error = model.optionsError {
                Text(error).conversationFont(ConversationMetrics.small).foregroundStyle(Theme.danger)
                Button("Try again") { Task { await model.loadOptions() } }
                    .buttonStyle(ConversationButtonStyle())
            }
            if !running.isEmpty {
                Text("Or open one from \(model.projectName)")
                    .conversationFont(ConversationMetrics.caption, weight: .medium)
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.top, Theme.Spacing.lg)
                ForEach(running) { summary in
                    Button { model.openExisting(summary) } label: { ConversationListRow(summary: summary) }
                        .buttonStyle(.plain)
                }
                if model.session.conversationsTruncated {
                    Text(ConversationWording.olderConversationsNotShown)
                        .conversationFont(ConversationMetrics.caption)
                        .foregroundStyle(Theme.textTertiary)
                }
            }
        }
    }
}
