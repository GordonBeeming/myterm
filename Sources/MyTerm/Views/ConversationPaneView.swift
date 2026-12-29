import MyTermCore
import MyTermUI
import SwiftUI

struct ConversationPaneView: View {
    let model: AppModel
    let workspaceID: WorkspaceID
    let tabGroupID: TabGroupID
    let tab: MyTermCore.Tab
    let pane: ConversationPaneSession
    let isFocused: Bool

    var body: some View {
        ConversationView(
            model: model.conversationViewModel(for: pane, workspaceID: workspaceID),
            isPaneFocused: isFocused,
            onFocus: select
        )
        // A click anywhere in the pane selects it, as it does in a terminal or browser pane.
        .simultaneousGesture(TapGesture().onEnded { select() })
        .id(pane.paneID)
    }

    func select() {
        model.focusPane(
            workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tab.id, paneID: pane.paneID,
            focusContent: false)
    }
}

/// The conversations the server already has, to open one in a tab.
struct ConversationPickerView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var summaries: [ConversationSummary] = []
    @State private var failure: String?
    @State private var isLoading = true

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            Text("Open conversation")
                .font(Theme.Font.ui(15, weight: .semibold))
                .foregroundStyle(Theme.textStrong)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.conversations.session?.conversationsTruncated == true {
                Text(ConversationWording.olderConversationsNotShown)
                    .font(Theme.Font.ui(12))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(Theme.Spacing.lg)
        .frame(width: 520, height: 440)
        .background(Theme.paneHeader)
        .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if isLoading {
            ProgressView()
        } else if let failure {
            Text(failure).foregroundStyle(Theme.textSecondary)
        } else if summaries.isEmpty {
            Text("No conversations yet.").foregroundStyle(Theme.textSecondary)
        } else {
            List(summaries, id: \.id) { summary in
                Button {
                    dismiss()
                    model.openExistingConversation(summary, into: model.conversationPickerDestination)
                } label: {
                    ConversationListRow(summary: summary)
                }
                .buttonStyle(.plain)
            }
            .scrollContentBackground(.hidden)
        }
    }

    private func load() async {
        defer { isLoading = false }
        let session = model.conversations.start()
        model.observeConversationSummaries()
        guard await model.conversations.waitForHost() else {
            failure = "The MyTerm server is not answering about conversations."
            return
        }
        do {
            summaries = try await session.list().filter { !$0.archived }
                .sorted { $0.updatedAt > $1.updatedAt }
        } catch {
            failure = "The conversations could not be listed: \(error.localizedDescription)"
        }
    }
}
