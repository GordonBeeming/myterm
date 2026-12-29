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

    static func makeServer() async throws -> CompanionConversationServer {
        guard let url = Bundle.main.url(forResource: "basic-events", withExtension: "jsonl") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let server = CompanionConversationServer(serverID: serverID, name: "Fixture server")
        await server.follow(try ScriptedConversationTransport(jsonl: Data(contentsOf: url)))
        return server
    }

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
