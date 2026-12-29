#if DEBUG
import MyTermCore
import SwiftUI

/// Previews replay the fixture the Rust and Swift tests share.
@MainActor
private enum ConversationPreview {
    static let log: [ConversationSequencedEvent] = {
        let url = URL(filePath: #filePath)
            .deletingLastPathComponent().appending(path: "../../../Tests/Fixtures/Conversation/basic-events.jsonl")
            .standardizedFileURL
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).compactMap {
            try? decoder.decode(ConversationSequencedEvent.self, from: Data($0))
        }
    }()

    /// The fixture up to a sequence number, or a new conversation when nil.
    static func model(upTo sequence: Int? = .max, disconnected: Bool = false) -> ConversationViewModel {
        let events = log.filter { $0.seq <= (sequence ?? 1) }
        let transport = ScriptedConversationTransport(events: events)
        let model = ConversationViewModel(
            session: ConversationSession(transport: transport, client: .init(name: "Preview", kind: .mac)),
            conversationID: sequence == nil ? nil : "conv-1",
            baseFolder: "/tmp/projects", serverName: "Studio",
            openURL: { _, _ in }, pickFolderElsewhere: { nil })
        if disconnected {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                await transport.disconnect()
            }
        }
        return model
    }
}

#Preview("Working") { ConversationView(model: ConversationPreview.model(upTo: 12)).frame(width: 760, height: 700) }
#Preview("Waiting for permission") {
    ConversationView(model: ConversationPreview.model(upTo: 14)).frame(width: 760, height: 700)
}
#Preview("Finished") { ConversationView(model: ConversationPreview.model()).frame(width: 760, height: 700) }
#Preview("New conversation") {
    ConversationView(model: ConversationPreview.model(upTo: nil)).frame(width: 560, height: 700)
}
#Preview("Reconnecting") {
    ConversationView(model: ConversationPreview.model(upTo: 12, disconnected: true)).frame(width: 760, height: 700)
}
#Preview("Settings open") {
    let model = ConversationPreview.model()
    model.isShowingSettings = true
    return ConversationView(model: model).frame(width: 760, height: 700)
}
#Preview("New conversation, settings open") {
    let model = ConversationPreview.model(upTo: nil)
    model.isShowingSettings = true
    return ConversationView(model: model).frame(width: 560, height: 700)
}
#Preview("Artifacts beside a wide pane") {
    let model = ConversationPreview.model()
    model.isShowingArtifacts = true
    return ConversationView(model: model).frame(width: 1100, height: 700)
}
#Preview("Compact") { ConversationView(model: ConversationPreview.model()).frame(width: 390, height: 780) }
#Preview("Server needs updating") {
    let model = ConversationPreview.model(upTo: nil)
    model.serverNeedsUpdate = true
    return ConversationView(model: model).frame(width: 560, height: 500)
}
#Preview("Agent not ready") {
    ConversationNotice(title: "Codex isn't ready on Studio", message: "Run codex login on Studio, then check again.") {
        Button("Check again") {}.buttonStyle(ConversationButtonStyle())
    }
    .frame(width: 420, height: 260)
}
#Preview("List rows and badges") {
    VStack(alignment: .leading) {
        ConversationStateBadge(state: .init(kind: .working, headline: "Run cargo test"))
        ConversationStateBadge(state: .init(kind: .waiting, waitingFor: .permission))
        ConversationStateBadge(state: .idle)
        ConversationListRow(summary: .init(
            id: "c", title: "Fast input drops", agent: .claude, baseFolder: "/tmp", folder: "/tmp/demo",
            state: .init(kind: .waiting, waitingFor: .message), updatedAt: "2026-12-28T00:00:00Z"))
    }
    .padding()
    .frame(width: 360)
}
#endif
