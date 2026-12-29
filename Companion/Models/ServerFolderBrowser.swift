import Foundation
import MyTermCore
import Observation

/// Walks the folders of a MyTerm server, one level at a time, from the root of its disk.
@MainActor
@Observable
final class ServerFolderBrowser {
    struct Request: Equatable {
        var path = "/"
        /// Applied by the server, which lists only so many folders.
        var filter: String?
        var attempt = 0
    }

    private(set) var request = Request()
    private(set) var names: [String] = []
    private(set) var isTruncated = false
    private(set) var isLoading = true
    private(set) var problem: String?

    var path: String { request.path }

    func open(_ name: String) {
        move(to: (path as NSString).appendingPathComponent(name))
    }

    func goUp() {
        move(to: (path as NSString).deletingLastPathComponent)
    }

    func filter(_ text: String) {
        request.filter = text.isEmpty ? nil : text
    }

    /// Jumps to a full path, for a folder that is not listed.
    func go(to path: String) {
        let typed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.hasPrefix("/") else {
            problem = "Type a full path, starting with /."
            isLoading = false
            return
        }
        move(to: (typed as NSString).standardizingPath)
    }

    func reload() {
        request.attempt += 1
    }

    func load(from session: ConversationSession?) async {
        let requested = request
        isLoading = true
        problem = nil
        do {
            guard let session else { throw ConversationSessionError.notConnected }
            let result = try await session.folders(in: requested.path, filter: requested.filter)
            guard requested == request else { return }
            names = result.entries.map(\.name)
            isTruncated = result.truncated
        } catch {
            guard requested == request, !Task.isCancelled else { return }
            problem = error.localizedDescription
        }
        isLoading = false
    }

    private func move(to path: String) {
        request = Request(path: path)
        names = []
        isTruncated = false
        isLoading = true
        problem = nil
    }
}
