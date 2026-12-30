import MyTermCore
import MyTermUI
import SafariServices
import SwiftUI

/// The conversations of a server, beside its terminals in the server sidebar.
struct ServerConversationSection: View {
    let scene: SceneModel
    let server: CompanionConversationServer
    let retry: () -> Void
    @AppStorage(CompanionConversationServer.settingKey) private var usesConversations = false
    @State private var choosesFolder = false

    var body: some View {
        Section("Conversations") {
            switch server.availability {
            case .checking:
                ProgressView("Checking for conversations")
            case .needsUpdate:
                Label(CompanionConversationServer.needsUpdateMessage, systemImage: "arrow.up.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("conversations-need-update")
            case .unreachable:
                Label("Conversations are unavailable.", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Button("Retry", action: retry)
            case .available:
                status
                rows
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch server.listStatus {
        case .live:
            EmptyView()
        case .connecting:
            ProgressView("Connecting")
        case .reconnecting:
            Label("Reconnecting. This list may be out of date.", systemImage: "arrow.clockwise")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            Button("Retry") { Task { await server.retryList() } }
        }
    }

    @ViewBuilder
    private var rows: some View {
        if server.conversations.isEmpty, server.listStatus == .live {
            Text("No conversations yet.").foregroundStyle(.secondary)
        }
        ForEach(server.conversations) { summary in
            Button {
                scene.showConversation(ConversationRoute(
                    serverID: server.serverID, conversationID: summary.id, baseFolder: summary.baseFolder))
            } label: {
                CompanionConversationRow(summary: summary)
            }
            .accessibilityIdentifier("conversation-\(summary.id)")
        }
        if let notice = server.olderConversationsNotice {
            Text(notice).font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("older-conversations-not-shown")
        }
        if usesConversations {
            Button("New conversation", systemImage: "plus.bubble") {
                if let unsent = server.resumedNewConversation() {
                    scene.showConversation(unsent)
                } else {
                    choosesFolder = true
                }
            }
                .accessibilityIdentifier("new-conversation")
                .sheet(isPresented: $choosesFolder) {
                    ServerFolderPicker(server: server) { folder in
                        choosesFolder = false
                        scene.showConversation(.new(serverID: server.serverID, baseFolder: folder))
                    }
                }
        }
    }
}

/// One conversation in the server sidebar. Its state is drawn with the glyphs a terminal's agent
/// has, so the two lists read the same way.
struct CompanionConversationRow: View {
    let summary: ConversationSummary

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            AgentSlot(attention: summary.state.agentActivity, identity: summary.agent.agentIdentity,
                      showsIdleIdentity: true) {
                Image(systemName: "bubble.left").foregroundStyle(.secondary)
            }
            .frame(width: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
                    Text(summary.title).lineLimit(1)
                    Spacer(minLength: 0)
                    if let updated = summary.updatedDate {
                        Text(updated, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text(Self.agentLine(summary))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.accessibilityLabel(summary))
    }

    static func agentLine(_ summary: ConversationSummary) -> String {
        [ConversationWording.agentName(summary.agent), summary.profile].compactMap { $0 }.joined(separator: " · ")
    }

    /// The glyph is silent, so the state is said in words.
    static func accessibilityLabel(_ summary: ConversationSummary) -> String {
        [summary.title, ConversationWording.stateDescription(summary.state), agentLine(summary)]
            .joined(separator: ", ")
    }
}

/// Asks for a folder on the server: one used before, or one found by browsing.
private struct ServerFolderPicker: View {
    let server: CompanionConversationServer
    let choose: (String) -> Void
    @State private var browser = ServerFolderBrowser()
    @State private var filter = ""
    @State private var typedPath = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if !server.usedBaseFolders.isEmpty {
                    Section("Used before") {
                        ForEach(server.usedBaseFolders, id: \.self) { folder in
                            Button(folder) { choose(folder) }
                        }
                    }
                }
                Section("Find a folder") {
                    TextField("Filter folders, start with . for hidden", text: $filter)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { browser.filter(filter) }
                    TextField("Full path, then Return", text: $typedPath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { browser.go(to: typedPath) }
                }
                Section(browser.path) {
                    if browser.path != "/" {
                        Button("Use this folder", systemImage: "checkmark") { choose(browser.path) }
                        Button("Up one folder", systemImage: "arrow.up") { browser.goUp() }
                    }
                    if let problem = browser.problem {
                        Text(problem).foregroundStyle(.secondary)
                        Button("Retry") { browser.reload() }
                    } else if browser.isLoading {
                        ProgressView()
                    }
                    ForEach(browser.names, id: \.self) { name in
                        Button(name, systemImage: "folder") { browser.open(name) }
                    }
                    if browser.isTruncated {
                        Text("Only the first folders are listed.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .onChange(of: browser.path) { filter = "" }
            .navigationTitle("Choose a folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
            .task(id: browser.request) { await browser.load(from: server.session) }
        }
    }
}

struct ConversationScreen: View {
    let scene: SceneModel
    let route: ConversationRoute
    /// Inside a workspace pane the workspace owns the navigation title.
    var embedded = false

    var body: some View {
        if let server = scene.conversations(for: route.serverID),
           let model = server.model(for: route) {
            ConversationPane(server: server, model: model, embedded: embedded)
                .onAppear { server.appeared(model, for: route) }
                .onDisappear { server.disappeared(model, for: route) }
                .id(ObjectIdentifier(model))
        } else {
            ContentUnavailableView("This conversation is not connected", systemImage: "bubble.left.and.bubble.right")
        }
    }
}

private struct ConversationPane: View {
    @Bindable var server: CompanionConversationServer
    let model: ConversationViewModel
    let embedded: Bool

    private var isPresenting: Bool { server.presentingModel == ObjectIdentifier(model) }

    var body: some View {
        titled
            .sheet(isPresented: Binding(
                get: { isPresenting && server.isPickingFolder },
                set: { if !$0 { server.finishPickingFolder(nil) } }
            )) {
                ServerFolderPicker(server: server) { server.finishPickingFolder($0) }
            }
            .sheet(item: Binding(get: { isPresenting ? server.presentedPage : nil },
                                 set: { server.presentedPage = $0 })) { page in
                SafariPage(url: page.url).ignoresSafeArea()
            }
            .alert("MyTerm", isPresented: Binding(
                get: { isPresenting && server.openProblem != nil },
                set: { if !$0 { server.openProblem = nil } }
            )) {
                Button("OK", role: .cancel) { server.openProblem = nil }
            } message: {
                Text(server.openProblem ?? "")
            }
    }

    @ViewBuilder
    private var titled: some View {
        if embedded {
            ConversationView(model: model)
        } else {
            ConversationView(model: model)
                .navigationTitle(model.title)
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// The conversations a paired Mac already has, for opening one in a pane.
struct OpenConversationSheet: View {
    let server: CompanionConversationServer
    let open: (ConversationSummary) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if server.conversations.isEmpty {
                    Text("No conversations yet.").foregroundStyle(.secondary)
                }
                ForEach(server.conversations) { summary in
                    Button {
                        open(summary)
                        dismiss()
                    } label: {
                        CompanionConversationRow(summary: summary)
                    }
                    .accessibilityIdentifier("conversation-\(summary.id)")
                }
                if let notice = server.olderConversationsNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Open a conversation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }
}

private struct SafariPage: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
