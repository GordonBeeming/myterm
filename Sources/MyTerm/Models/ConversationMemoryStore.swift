import Foundation
import MyTermCore
import MyTermUI

/// What each workspace last chose for a new conversation, and the folders it has worked in.
/// Kept beside the workspace file, not in it: losing it costs a few clicks and nothing else.
@MainActor
final class ConversationMemoryStore {
    private struct Folder: Codable {
        var path: String
        var lastUsed: Date
    }

    private struct Entry: Codable {
        var picks = ConversationPicks()
        var folders: [Folder] = []
    }

    static let maximumFolders = 20

    private let url: URL
    private var entries: [String: Entry]
    /// Why the saved file could not be read, for the host to show once.
    private(set) var loadFailure: Error?

    init(url: URL) {
        self.url = url
        do {
            entries = try JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            entries = [:]
        } catch {
            entries = [:]
            loadFailure = error
        }
    }

    /// Whether this Mac has ever turned conversations on or shown one. A paired device can start a
    /// conversation while the Mac is closed, so only the server can say what it holds: from then
    /// on every launch starts the host and asks.
    var hasUsedConversations: Bool {
        FileManager.default.fileExists(atPath: usedURL.path)
    }

    func recordConversationsUsed() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: usedURL, options: .atomic)
    }

    private var usedURL: URL {
        url.deletingLastPathComponent().appending(path: "conversations-used", directoryHint: .notDirectory)
    }

    /// The finished conversations the person has already seen, each with the summary's
    /// `updatedAt` at the time, so a turn that finished while MyTerm was closed still shows.
    func readConversations() -> [String: String] {
        do {
            return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: readURL))
        } catch CocoaError.fileReadNoSuchFile {
            return [:]
        } catch {
            loadFailure = error
            return [:]
        }
    }

    func saveReadConversations(_ read: [String: String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(read).write(to: readURL, options: .atomic)
    }

    private var readURL: URL {
        url.deletingLastPathComponent().appending(path: "conversations-read.json", directoryHint: .notDirectory)
    }

    func picks(for workspaceID: WorkspaceID) -> ConversationPicks {
        entries[key(workspaceID)]?.picks ?? ConversationPicks()
    }

    func usedFolders(for workspaceID: WorkspaceID) -> [ConversationUsedFolder] {
        (entries[key(workspaceID)]?.folders ?? []).map { ConversationUsedFolder(path: $0.path, lastUsed: $0.lastUsed) }
    }

    func save(_ picks: ConversationPicks, for workspaceID: WorkspaceID) throws {
        entries[key(workspaceID), default: Entry()].picks = picks
        try write()
    }

    func recordFolder(_ path: String, for workspaceID: WorkspaceID, at date: Date = Date()) throws {
        var folders = entries[key(workspaceID)]?.folders ?? []
        folders.removeAll { $0.path == path }
        folders.insert(Folder(path: path, lastUsed: date), at: 0)
        entries[key(workspaceID), default: Entry()].folders = Array(folders.prefix(Self.maximumFolders))
        try write()
    }

    private func key(_ workspaceID: WorkspaceID) -> String {
        workspaceID.rawValue.uuidString
    }

    private func write() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}
