import Foundation
import MyTermCore
import Observation

/// The Mac owns this catalog and the account's other devices get it through workspace sync.
@MainActor
@Observable
final class DesktopTerminalSnippetStore {
    static let shared: DesktopTerminalSnippetStore = {
        #if (DEBUG && MYTERM_RUST_WORKSPACES) || MYTERM_RUST_RELEASE_REHEARSAL
        if let suite = ProcessInfo.processInfo.environment["MYTERM_USER_DEFAULTS_SUITE"],
           let defaults = UserDefaults(suiteName: suite) {
            return DesktopTerminalSnippetStore(defaults: defaults)
        }
        #endif
        return DesktopTerminalSnippetStore()
    }()
    private(set) var snippets: [TerminalSnippet]
    @ObservationIgnored private let defaults: UserDefaults
    /// Told after each change, so the account copy can follow.
    @ObservationIgnored var onChange: (() -> Void)?
    private static let storageKey = "terminalSnippets.v1"
    static let maximumUTF8Bytes = 64 * 1_024

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        snippets = defaults.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([TerminalSnippet].self, from: $0) } ?? []
    }

    @discardableResult
    func save(_ snippet: TerminalSnippet) -> Bool {
        var snippet = snippet
        snippet.title = snippet.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !snippet.title.isEmpty, snippet.title.utf8.count <= 256, !snippet.text.isEmpty,
              snippet.text.utf8.count <= Self.maximumUTF8Bytes else { return false }
        // Bound the entire catalog so a workspace snapshot stays below the encrypted frame limit.
        let others = snippets.filter { $0.id != snippet.id }
        guard others.count < 100,
              let encodedSnippet = try? JSONEncoder().encode(snippet), encodedSnippet.count <= 96 * 1_024,
              let encodedCatalog = try? JSONEncoder().encode(others + [snippet]),
              encodedCatalog.count <= 192 * 1_024 else { return false }
        if let index = snippets.firstIndex(where: { $0.id == snippet.id }) { snippets[index] = snippet }
        else { snippets.append(snippet) }
        persist()
        return true
    }

    func remove(_ id: UUID) {
        snippets.removeAll { $0.id == id }
        persist()
    }

    /// Takes the entries the account holds, which other devices may have changed.
    func replaceFromAccount(_ entries: [TerminalSnippet]) {
        guard entries != snippets else { return }
        snippets = entries
        persist()
    }

    /// A workspace's entries belong to its lifetime. Globals and other workspaces are untouched.
    func removeWorkspace(_ workspaceID: UUID) {
        let previousCount = snippets.count
        snippets.removeAll { $0.workspaceID == workspaceID }
        if snippets.count != previousCount { persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(snippets) { defaults.set(data, forKey: Self.storageKey) }
        onChange?()
    }
}
