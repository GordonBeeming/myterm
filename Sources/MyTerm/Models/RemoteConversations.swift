import Foundation
import MyTermCore
import MyTermRemote
import Observation

/// One connection to another server's conversations, and how to end it.
struct RemoteConversationLink {
    let transport: any ConversationTransport
    let close: @Sendable () -> Void

    init(transport: any ConversationTransport, close: @escaping @Sendable () -> Void) {
        self.transport = transport
        self.close = close
    }

    init(_ link: RelayServerLink) {
        transport = AccountConversationTransport(link: link)
        close = { Task { await link.close() } }
        Task { await link.startConversations() }
    }
}

/// Conversations over the relay stream a server link owns.
private struct AccountConversationTransport: ConversationTransport {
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

/// The conversations of each other server, each kept apart from this Mac's: folders, choices and
/// what has been read belong to the server they came from.
@MainActor
@Observable
final class RemoteConversations {
    /// Goes up after a server's conversations are first asked for, for views that list them all.
    private(set) var generation = 0
    @ObservationIgnored private(set) var coordinators: [String: ConversationCoordinator] = [:]
    @ObservationIgnored private let directory: URL
    /// Told of each coordinator once, to follow its list and states.
    @ObservationIgnored var onCreate: ((String, ConversationCoordinator) -> Void)?

    init(directory: URL) {
        self.directory = directory
    }

    func coordinator(
        for serverID: String, connect: @escaping @MainActor () -> RemoteConversationLink?
    ) -> ConversationCoordinator {
        if let held = coordinators[serverID] { return held }
        let coordinator = ConversationCoordinator(
            server: nil,
            memory: ConversationMemoryStore(url: directory
                .appending(path: Self.folderName(serverID), directoryHint: .isDirectory)
                .appending(path: "conversation-memory.json", directoryHint: .notDirectory)),
            remote: connect)
        coordinators[serverID] = coordinator
        // Later, because a pane asks while SwiftUI is drawing it.
        Task { [weak self, weak coordinator] in
            guard let self, let coordinator, coordinators[serverID] === coordinator else { return }
            generation &+= 1
            onCreate?(serverID, coordinator)
        }
        return coordinator
    }

    /// A server's id comes from the account, so it is not trusted as a path.
    static func folderName(_ serverID: String) -> String {
        String(serverID.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") ? $0 : "_" }.prefix(80))
    }

    func closeAll() {
        for coordinator in coordinators.values { coordinator.stop() }
        coordinators = [:]
        generation &+= 1
    }
}
