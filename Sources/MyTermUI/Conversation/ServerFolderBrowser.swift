import Foundation
import MyTermCore
import Observation

/// Walks the folders of the server a conversation runs on, which need not be this device.
@MainActor
@Observable
public final class ServerFolderBrowser {
    public struct Request: Equatable, Sendable {
        public var path = "/"
        /// Applied by the server, which lists only so many folders.
        public var filter: String?
        public var attempt = 0
    }

    public private(set) var request = Request()
    public private(set) var names: [String] = []
    public private(set) var isTruncated = false
    public private(set) var isLoading = true
    public private(set) var problem: String?

    public init() {}

    public var path: String { request.path }

    public func open(_ name: String) {
        move(to: (path as NSString).appendingPathComponent(name))
    }

    public func goUp() {
        move(to: (path as NSString).deletingLastPathComponent)
    }

    public func filter(_ text: String) {
        request.filter = text.isEmpty ? nil : text
    }

    /// Jumps to a full path, for a folder that is not listed.
    public func go(to path: String) {
        let typed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard typed.hasPrefix("/") else {
            problem = "Type a full path, starting with /."
            isLoading = false
            return
        }
        move(to: (typed as NSString).standardizingPath)
    }

    public func reload() {
        request.attempt += 1
    }

    public func load(from session: ConversationSession?) async {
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
