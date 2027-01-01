import Foundation
import MyTermCore
import Observation

/// A pane asking for a folder on another server, where this Mac's open panel cannot look.
@MainActor
@Observable
final class ServerFolderPicks {
    struct Request: Identifiable {
        let id = UUID()
        let paneID: PaneID
        let serverName: String
        let session: ConversationSession
        let usedFolders: [String]
    }

    private(set) var request: Request?
    @ObservationIgnored private var answer: CheckedContinuation<String?, Never>?

    /// The chosen folder, or nil when the person backed out or another pane asked.
    func pick(paneID: PaneID, serverName: String, session: ConversationSession, usedFolders: [String]) async -> String? {
        finish(nil)
        return await withCheckedContinuation { continuation in
            answer = continuation
            request = Request(paneID: paneID, serverName: serverName, session: session, usedFolders: usedFolders)
        }
    }

    /// Safe to call more than once.
    func finish(_ path: String?) {
        request = nil
        answer?.resume(returning: path)
        answer = nil
    }
}
