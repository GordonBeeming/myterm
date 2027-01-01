import MyTermCore
import MyTermUI
import SafariServices
import SwiftUI

/// One conversation in a list. Its state is drawn with the glyphs a terminal's agent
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
struct ServerFolderPicker: View {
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
    private let openedRoute: ConversationRoute
    /// Inside a workspace pane the workspace owns the navigation title.
    private let embedded: Bool
    @State private var choosesFolder = false

    init(scene: SceneModel, route: ConversationRoute, embedded: Bool = false) {
        self.scene = scene
        openedRoute = route
        self.embedded = embedded
    }

    private var route: ConversationRoute { scene.currentConversationRoute(openedRoute) }

    var body: some View {
        if let problem = scene.serverProblem(route.serverID) {
            ContentUnavailableView(problem, systemImage: "network.slash",
                                   description: Text("This conversation resumes once the server is ready."))
        } else if let server = scene.conversations(for: route.serverID) {
            if route.conversationID == nil, route.baseFolder.isEmpty, let tabID = route.tabID {
                ContentUnavailableView {
                    Label("Choose a folder", systemImage: "folder")
                } description: {
                    Text("The conversation starts in a folder on \(server.name).")
                } actions: {
                    Button("Choose folder") { choosesFolder = true }.buttonStyle(.borderedProminent)
                }
                .sheet(isPresented: $choosesFolder) {
                    ServerFolderPicker(server: server) { folder in
                        choosesFolder = false
                        Task { await choose(folder, tabID: tabID) }
                    }
                }
            } else if let model = server.model(for: route) {
                ConversationPane(scene: scene, server: server, model: model, embedded: embedded)
                    .onAppear { server.appeared(model, for: route) }
                    .onDisappear { server.disappeared(model, for: route) }
                    .id(ObjectIdentifier(model))
            } else {
                ProgressView("Connecting to \(server.name)")
            }
        } else {
            ContentUnavailableView("This conversation is not connected", systemImage: "bubble.left.and.bubble.right")
        }
    }

    private func choose(_ folder: String, tabID: UUID) async {
        do {
            try await scene.account?.edit { layout in
                try layout.updateTab(tabID) { tab in
                    tab.conversation?.baseFolder = folder
                    tab.conversation?.folder = folder
                }
            }
        } catch { scene.errorMessage = error.localizedDescription }
    }
}

private struct ConversationPane: View {
    let scene: SceneModel
    @Bindable var server: CompanionConversationServer
    let model: ConversationViewModel
    let embedded: Bool

    private var isPresenting: Bool { server.presentingModel == ObjectIdentifier(model) }

    var body: some View {
        titled
            .onChange(of: server.serverTarget) { _, target in
                guard isPresenting, let target else { return }
                server.serverTarget = nil
                Task { await scene.openFromConversation(target.url, route: target.route) }
            }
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

/// The conversations a server already has, for opening one in a pane.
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
