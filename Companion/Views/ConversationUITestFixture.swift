import MyTermCore
import SwiftUI

#if DEBUG
/// A server entry backed by a recorded conversation, so the sidebar and the conversation screen
/// can be driven on a simulator without a paired server.
struct ConversationUITestFixture: View {
    static let serverID = "fixture-server"

    @State private var scene = SceneModel()
    @State private var preferredColumn = NavigationSplitViewColumn.sidebar
    @State private var failure: String?

    static func makeServer(serverID: String = serverID) async throws -> CompanionConversationServer {
        guard let url = Bundle.main.url(forResource: "basic-events", withExtension: "jsonl") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let server = CompanionConversationServer(serverID: serverID, name: "Fixture server")
        let transport = try ScriptedConversationTransport(jsonl: Data(contentsOf: url))
        for question in groupedQuestion {
            try await transport.append(.promptRequested(question))
        }
        // The scripted server's own catalogue covers `/`, `$`, a disabled entry and an argument hint.
        await server.follow(transport)
        return server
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
        scene.showConversation(ConversationRoute(serverID: server.serverID, conversationID: summary.id,
                                                 baseFolder: summary.baseFolder))
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $preferredColumn) {
            List {
                if let failure {
                    Text(failure)
                } else if let server = scene.conversationServer {
                    ServerConversationSection(scene: scene, server: server, retry: {})
                }
            }
            .navigationTitle("Fixture server")
            .toolbar {
                ToolbarItem(placement: .bottomBar) {
                    Button("Settings", systemImage: "gear") { scene.sheet = .settings }
                }
            }
        } detail: {
            DetailColumn(scene: scene, showsNativeSessions: true)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: scene.path) { _, path in
            if !path.isEmpty { preferredColumn = .detail }
        }
        .task {
            do {
                let server = try await Self.makeServer()
                scene.conversationServer = server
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
