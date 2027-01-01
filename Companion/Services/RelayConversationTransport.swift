import Foundation
import MyTermCore
import MyTermRemote

/// What the app does to a conversation connection as a whole.
protocol ConversationLink: Sendable {
    func suspend() async
    func resume() async
    func reset() async
    func close() async
}

extension RelayServerLink: ConversationLink {}

/// Conversations over the relay stream a server link owns, so they share it with the terminal.
struct RelayConversationTransport: ConversationTransport {
    let events: AsyncStream<ConversationTransportEvent>
    /// The route between can be older than the host, so only what it says it carries is used.
    let isRelayed = true
    private let link: RelayServerLink

    init(link: RelayServerLink) {
        self.link = link
        let queue = link.conversationQueue
        // Pulled one at a time, so nothing piles up past the link's own bounded queue.
        events = AsyncStream(unfolding: {
            switch await queue.next() {
            case .connected: .connected
            case .disconnected: .disconnected
            case .frame(let frame): .frame(ConversationFrame(kind: frame.kind, payload: frame.payload))
            case nil: nil
            }
        })
    }

    func send(_ frame: ConversationFrame) async throws {
        try await link.sendConversation(RelayConversationFrame(kind: frame.kind, payload: frame.payload))
    }
}
