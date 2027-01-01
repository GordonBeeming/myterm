import Foundation
import MyTermCore
import os

/// What the user removed here and the account has not been told about yet.
///
/// Each removal is written down as it happens, from the change that made it, so quitting before it
/// is sent does not bring the item back. An item that is merely missing after a launch is never
/// recorded: a store that failed to load looks the same as one that was emptied.
@MainActor
final class AccountDeletionLog {
    private(set) var deleted: Set<UUID> = []
    /// Set while the account's own changes are applied, which are not removals made here.
    var isApplyingAccount = false

    private let file: URL
    private let items: @MainActor () -> Set<UUID>
    private var seen: Set<UUID>

    init(file: URL, items: @escaping @MainActor () -> Set<UUID>) {
        self.file = file
        self.items = items
        seen = items()
        do {
            deleted = try JSONDecoder().decode(Set<UUID>.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            // Losing the list brings removed items back, which the user can remove again.
            Self.log("Removals waiting to be sent could not be read: \(error.localizedDescription)")
        }
    }

    nonisolated static func items(of snapshot: WorkspaceStoreSnapshot, snippets: [TerminalSnippet]) -> Set<UUID> {
        var result = Set(snapshot.folders.map(\.id.rawValue))
        for workspace in snapshot.workspaces {
            result.insert(workspace.id.rawValue)
            result.formUnion(workspace.allTabs.map(\.id.rawValue))
        }
        result.formUnion(snippets.map(\.id))
        return result
    }

    /// Call after every change, before anything else can happen to it.
    func contentChanged() {
        let now = items()
        defer { seen = now }
        guard !isApplyingAccount else { return }
        // A closed item can come back, by undo, and is then no longer removed.
        let next = deleted.union(seen.subtracting(now)).subtracting(now)
        if next != deleted { save(next) }
    }

    func sent(_ ids: Set<UUID>) {
        if !deleted.isDisjoint(with: ids) { save(deleted.subtracting(ids)) }
    }

    private func save(_ next: Set<UUID>) {
        deleted = next
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: file, options: .atomic)
        } catch {
            Self.log("A removal could not be written down: \(error.localizedDescription)")
        }
    }

    private static func log(_ message: String) {
        Logger(subsystem: "com.gordonbeeming.myterm", category: "account-workspaces")
            .error("\(message, privacy: .public)")
    }
}
