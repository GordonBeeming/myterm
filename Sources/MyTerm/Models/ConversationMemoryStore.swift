import Foundation
import MyTermCore
import MyTermUI

/// What was last used for a new conversation in each folder, and each workspace's last project and
/// the folders it has worked in.
/// Kept beside the workspace file, not in it: losing it costs a few clicks and nothing else.
@MainActor
final class ConversationMemoryStore {
    private struct Folder: Codable {
        var path: String
        var lastUsed: Date
    }

    private struct Entry: Codable {
        /// Only the project is kept here; an older version also reads and writes the rest.
        var picks = ConversationPicks()
        var folders: [Folder] = []
    }

    static let maximumFolders = 20

    private let url: URL
    private var entries: [String: Entry]
    private var choices: [String: ConversationPicks]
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
        do {
            choices = try JSONDecoder().decode(
                [String: ConversationPicks].self, from: Data(contentsOf: Self.choicesURL(beside: url)))
        } catch CocoaError.fileReadNoSuchFile {
            choices = [:]
        } catch {
            choices = [:]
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
        try createDirectory()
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
        try createDirectory()
        try JSONEncoder().encode(read).write(to: readURL, options: .atomic)
    }

    private var readURL: URL {
        url.deletingLastPathComponent().appending(path: "conversations-read.json", directoryHint: .notDirectory)
    }

    func lastProject(for workspaceID: WorkspaceID) -> String? {
        entries[key(workspaceID)]?.picks.project
    }

    /// What was last used in `folder`, nil when no conversation was started there.
    func choices(forFolder folder: String) -> ConversationPicks? {
        choices[Self.key(folder)]
    }

    func saveChoices(_ picks: ConversationPicks, forFolder folder: String) throws {
        var picks = picks
        picks.project = nil
        choices[Self.key(folder)] = picks
        try createDirectory()
        try JSONEncoder().encode(choices).write(to: Self.choicesURL(beside: url), options: .atomic)
    }

    private static func choicesURL(beside url: URL) -> URL {
        url.deletingLastPathComponent().appending(path: "conversation-projects.json", directoryHint: .notDirectory)
    }

    /// The folder on disk, so another way of writing its path finds the same choices, and a folder
    /// that only looks alike never gets permissions agreed to somewhere else.
    private static func key(_ folder: String) -> String {
        URL(fileURLWithPath: folder, isDirectory: true).resolvingSymlinksInPath().path
    }

    func usedFolders(for workspaceID: WorkspaceID) -> [ConversationUsedFolder] {
        (entries[key(workspaceID)]?.folders ?? []).map { ConversationUsedFolder(path: $0.path, lastUsed: $0.lastUsed) }
    }

    func saveProject(_ project: String?, for workspaceID: WorkspaceID) throws {
        entries[key(workspaceID), default: Entry()].picks = ConversationPicks(project: project)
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

    private func createDirectory() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    private func write() throws {
        try createDirectory()
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }
}
