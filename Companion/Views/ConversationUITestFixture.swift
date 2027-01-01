import MyTermCore
import MyTermRemote
import MyTermUI
import SwiftUI

#if DEBUG
/// A server entry backed by a recorded conversation, so the sidebar and the conversation screen
/// can be driven on a simulator without a server.
struct ConversationUITestFixture: View {
    static let serverID = "fixture-server"

    @State private var scene = SceneModel()
    @State private var preferredColumn = NavigationSplitViewColumn.sidebar
    @State private var failure: String?

    static func makeServer(serverID: String = serverID) async throws -> CompanionConversationServer {
        guard let url = Bundle.main.url(forResource: "basic-events", withExtension: "jsonl") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let server = CompanionConversationServer(serverID: serverID, name: showsAttachments ? "Studio Mac" : "Fixture server")
        let transport = try ScriptedConversationTransport(jsonl: Data(contentsOf: url))
        if showsAttachments {
            await transport.setFeatures([ConversationFeature.images, "uploadedImages"])
        } else {
            // A blocking question covers the composer, which the attachment screens are about.
            for question in groupedQuestion {
                try await transport.append(.promptRequested(question))
            }
        }
        // The scripted server's own catalogue covers `/`, `$`, a disabled entry and an argument hint.
        await server.follow(transport)
        return server
    }

    private static var showsAttachments: Bool {
        ProcessInfo.processInfo.arguments.contains("-MyTermUITestConversationAttachments")
    }

    /// Stands for the server's uploads, so attachments can be seen without one.
    private static func attachmentFiles() -> ConversationImageFiles {
        ConversationImageFiles(
            cache: FileManager.default.temporaryDirectory.appending(path: "fixture-attachments"),
            upload: { _, _, _ in "/srv/uploads/\(UUID().uuidString).png" },
            uploadFile: { _, name, _, _ in "/srv/uploads/\(name)" },
            load: { _ in throw CocoaError(.fileNoSuchFile) })
    }

    private static func screenshot(_ title: String, _ color: UIColor) -> ConversationImageFiles.Source {
        let size = CGSize(width: 600, height: 400)
        return .data(UIGraphicsImageRenderer(size: size).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            (title as NSString).draw(at: CGPoint(x: 40, y: 170), withAttributes: [
                .font: UIFont.boldSystemFont(ofSize: 56), .foregroundColor: UIColor.white,
            ])
        })
    }

    /// One message sent with four images and a file, and a second one waiting in the composer.
    private func attach(to model: ConversationViewModel) async throws {
        let notes = FileManager.default.temporaryDirectory.appending(path: "release-notes.txt")
        try Data("Release notes".utf8).write(to: notes)
        let sources: [ConversationImageFiles.Source] = [
            Self.screenshot("Home", .systemIndigo), Self.screenshot("Cart", .systemTeal),
            Self.screenshot("Checkout", .systemOrange), Self.screenshot("Receipt", .systemPink),
            .document(notes),
        ]
        await model.activate()
        while !model.isLive { try await Task.sleep(for: .milliseconds(50)) }
        for text in ["Compare these screens with the notes ", "Now check these again "] {
            guard let placeholders = model.attach(sources) else { return }
            model.draft = text + placeholders
            while !model.canSend { try await Task.sleep(for: .milliseconds(50)) }
            if text.hasPrefix("Compare") { await model.send() }
        }
    }

    /// Two questions asked in one go, the first with previews to choose between.
    static let groupedQuestion = [
        ConversationPrompt(
            prompt: "q-scope", turn: "t-question", kind: .question, title: "Which reconnect should change?",
            options: [
                ConversationPromptOption(id: "relay", label: "Relay only",
                                         description: "Leaves direct connections as they are.",
                                         preview: "relay.reconnect()"),
                ConversationPromptOption(id: "both", label: "Relay and direct",
                                         description: "One retry rule for both.", preview: "link.reconnect()"),
            ],
            blocking: true, group: "g-reconnect", index: 0, count: 2),
        ConversationPrompt(
            prompt: "q-retry", turn: "t-question", kind: .question, title: "How should the reconnect retry?",
            options: [
                ConversationPromptOption(id: "backoff", label: "Back off, up to 30 seconds",
                                         description: "Doubles the wait after each failure."),
                ConversationPromptOption(id: "fixed", label: "Fixed 2 seconds",
                                         description: "Simple, and noisy on a dead relay."),
            ],
            blocking: true, group: "g-reconnect", index: 1, count: 2),
    ]

    private func openFirst(of server: CompanionConversationServer) async throws {
        while server.conversations.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        guard let summary = server.conversations.first else { return }
        let route = ConversationRoute(serverID: server.serverID, conversationID: summary.id,
                                      baseFolder: summary.baseFolder)
        if Self.showsAttachments { server.imageFiles = Self.attachmentFiles() }
        scene.showConversation(route)
        if Self.showsAttachments, let model = server.model(for: route) { try await attach(to: model) }
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $preferredColumn) {
            List {
                if let failure {
                    Text(failure)
                } else if let server = scene.conversations(for: Self.serverID) {
                    ForEach(server.conversations) { summary in
                        Button {
                            scene.showConversation(ConversationRoute(
                                serverID: server.serverID, conversationID: summary.id,
                                baseFolder: summary.baseFolder))
                        } label: {
                            CompanionConversationRow(summary: summary)
                        }
                        .accessibilityIdentifier("conversation-\(summary.id)")
                    }
                }
            }
            .navigationTitle(Self.showsAttachments ? "Studio Mac" : "Fixture server")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button("Settings", systemImage: "gear") { scene.sheet = .settings }
                }
            }
        } detail: {
            DetailColumn(scene: scene)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: scene.path) { _, path in
            if !path.isEmpty { preferredColumn = .detail }
        }
        .task {
            do {
                let server = try await Self.makeServer()
                let account = AccountModel(accountID: AccountUITestFixture.uuid(2),
                                           relayOrigin: "https://fixture.invalid",
                                           approvingServer: AccountLayout.Server(
                                            id: Self.serverID, name: "Fixture server", platform: "linux",
                                            signingKey: ""))
                account.serverOverride = { _ in nil }
                account.adopt(server)
                scene.account = account
                if ProcessInfo.processInfo.arguments.contains("-MyTermUITestConversationOpen") {
                    try await openFirst(of: server)
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
#endif
