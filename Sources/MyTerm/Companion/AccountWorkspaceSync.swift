import CryptoKit
import Foundation
import MyTermCore
import MyTermRemote
import os

/// The account copy as the sync needs it, so it can be tested without a relay.
protocol AccountWorkspaceLayouts: Sendable {
    func currentLayout() async -> AccountLayout?
    func edit(_ change: @Sendable (inout AccountLayout) throws -> Void) async throws
    func refresh() async throws
    func currentRevision() async -> Int64
}

extension AccountLayoutStore: AccountWorkspaceLayouts {
    func currentLayout() async -> AccountLayout? { current }
    func currentRevision() async -> Int64 { revision }
}

/// Keeps this Mac's workspaces and the account's one copy the same.
///
/// Selection, focus and expansion stay here. A change made elsewhere closes and opens panes, and
/// never stops or restarts a shell.
@MainActor
final class AccountWorkspaceSync {
    /// What has to survive a restart for the next launch to tell a tab closed elsewhere from one
    /// made here.
    struct State: Codable, Equatable {
        var account: String
        var hasSynced = false
        var lineage: String?
        var known: Set<UUID> = []
        /// The session last sent for each tab, so one changed elsewhere is not written over.
        var sentSessions: [UUID: UUID] = [:]
        /// Empty placeholders of a store that lost or never had its content. Not uploaded until
        /// something is done with them.
        var localOnly: Set<UUID> = []
        /// What the account and this Mac last agreed on, so that a change made while nothing was
        /// syncing is still seen as a change made here.
        var agreed: WorkspaceStoreSnapshot?
        var agreedSnippets: [TerminalSnippet]?
        /// Written before the account's copy is applied and cleared once the result is saved.
        /// Finding it means the app ended in between, with the workspaces perhaps already changed.
        var applying: Applying?
    }

    struct Applying: Codable, Equatable {
        var known: Set<UUID>
        var sessions: [UUID: UUID]
    }

    private static let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "account-workspaces")

    private let store: WorkspaceStore
    private let layouts: any AccountWorkspaceLayouts
    private let account: String
    private let server: AccountServerIdentity
    private let clientEndpointID: String?
    private let browserPolicy: (@MainActor (Workspace) -> AccountLayout.BrowserPolicy)?
    private let stateFile: URL
    private let sessionID: @MainActor (TerminalSessionID) -> UUID?
    private let apply: @MainActor (AccountWorkspaceImport.Result) throws -> Void
    private let snippets: DesktopTerminalSnippetStore
    private let removals: AccountDeletionLog
    private let isRunningShell: @MainActor (TerminalSessionID) -> Bool
    private let now: () -> Date
    /// Told the account's copy each time it is read, for what is not part of the workspaces.
    var onLayout: ((AccountLayout) -> Void)?
    /// Told the revision the account holds once a change made here has reached it.
    var onSent: ((Int64) -> Void)?
    private var state: State
    private var baseline: WorkspaceStoreSnapshot
    private var baselineSnippets: [TerminalSnippet]
    /// Tabs the saved agreement holds that were gone at launch without a removal made here.
    private var missing: Set<UUID> = []
    private var checkedPlaceholders = false
    private var running = false
    private var again = false
    private var stopped = false
    private var loop: Task<Void, Never>?
    private var debounce: Task<Void, Never>?

    init(store: WorkspaceStore, layouts: any AccountWorkspaceLayouts, account: String,
         server: AccountServerIdentity, clientEndpointID: String? = nil,
         browserPolicy: (@MainActor (Workspace) -> AccountLayout.BrowserPolicy)? = nil, stateFile: URL,
         sessionID: @escaping @MainActor (TerminalSessionID) -> UUID?,
         apply: @escaping @MainActor (AccountWorkspaceImport.Result) throws -> Void,
         snippets: DesktopTerminalSnippetStore, removals: AccountDeletionLog,
         isRunningShell: @escaping @MainActor (TerminalSessionID) -> Bool = { _ in true },
         now: @escaping () -> Date = Date.init) {
        self.store = store
        self.layouts = layouts
        self.account = account
        self.server = server
        self.clientEndpointID = clientEndpointID
        self.browserPolicy = browserPolicy
        self.stateFile = stateFile
        self.sessionID = sessionID
        self.apply = apply
        self.snippets = snippets
        self.removals = removals
        self.isRunningShell = isRunningShell
        self.now = now
        let saved = try? Data(contentsOf: stateFile)
        let decoded = saved.flatMap { try? JSONDecoder().decode(State.self, from: $0) }
        var state = decoded.flatMap { $0.account == account ? $0 : nil } ?? State(account: account)
        if let applying = state.applying {
            // What reached the workspaces came from the account: none of it is ours to send. The
            // agreement predates it, so it can no longer tell an edit made here from that.
            let tabs = store.snapshot.workspaces.flatMap(\.allTabs)
            state.known.formUnion(applying.known.intersection(
                AccountDeletionLog.items(of: store.snapshot, snippets: snippets.snippets)))
            for tab in tabs {
                guard let session = applying.sessions[tab.id.rawValue], let terminal = tab.terminalSession,
                      sessionID(terminal.id) == session else { continue }
                state.sentSessions[tab.id.rawValue] = session
            }
            state.agreed = nil
            state.agreedSnippets = nil
            state.applying = nil
        }
        self.state = state
        (baseline, baselineSnippets) = Self.start(from: state, store: store, snippets: snippets.snippets)
        if let agreed = state.agreed {
            missing = Set(agreed.workspaces.flatMap(\.allTabs).map(\.id.rawValue))
                .subtracting(store.snapshot.workspaces.flatMap(\.allTabs).map(\.id.rawValue))
                .subtracting(removals.deleted)
        }
    }

    /// Where this run starts comparing from. Nothing missing from it counts as deleted: removals
    /// are recorded as they happen, so what the saved agreement holds and this Mac no longer does
    /// is left out. A store that did not load cleanly is taken as it is, since its old values are
    /// not edits.
    private static func start(from state: State, store: WorkspaceStore,
                              snippets: [TerminalSnippet]) -> (WorkspaceStoreSnapshot, [TerminalSnippet]) {
        let current = store.snapshot
        guard var agreed = state.agreed, !lostContent(store.loadReport) else { return (current, snippets) }
        let folders = Set(current.folders.map(\.id))
        let workspaces = Set(current.workspaces.map(\.id))
        agreed.folders.removeAll { !folders.contains($0.id) }
        agreed.workspaces.removeAll { !workspaces.contains($0.id) }
        let held = Set(snippets.map(\.id))
        return (agreed, (state.agreedSnippets ?? snippets).filter { held.contains($0.id) })
    }

    private static func lostContent(_ report: WorkspaceStoreLoadReport) -> Bool {
        report.droppedElementCount > 0 || report.identifierRepairCount > 0
            || report.structuralRepairCount > 0 || report.preservedNothing
    }

    deinit {
        loop?.cancel()
        debounce?.cancel()
    }

    /// Syncs now, and then every `interval`.
    func start(interval: Duration = .seconds(15)) {
        guard loop == nil else { return }
        stopped = false
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    /// A pass already under way ends without touching the workspaces, which may belong to another
    /// account by then.
    func stop() {
        stopped = true
        loop?.cancel()
        debounce?.cancel()
        loop = nil
        debounce = nil
    }

    /// Removes denials only when the user has confirmed the authoritative device list. Active
    /// device policies remain owned by their endpoint and are never cleared here.
    func clearObsoleteBrowserDenials(knownEndpointIDs: Set<String>) async throws -> Int {
        try await layouts.refresh()
        guard let current = await layouts.currentLayout() else { return 0 }
        let obsolete = Set(current.workspaces.flatMap { workspace in
            workspace.browserPolicies.compactMap { endpoint, policy in
                !policy.allowed && endpoint != clientEndpointID && !knownEndpointIDs.contains(endpoint) ? endpoint : nil
            }
        })
        guard !obsolete.isEmpty else { return 0 }
        try await layouts.edit { layout in
            for index in layout.workspaces.indices {
                for endpoint in obsolete where layout.workspaces[index].browserPolicies[endpoint]?.allowed == false {
                    layout.workspaces[index].browserPolicies.removeValue(forKey: endpoint)
                }
            }
        }
        await sync()
        return obsolete.count
    }

    /// Sends a change soon after it is made, once a burst of them has settled.
    func storeChanged(delay: Duration = .seconds(1)) {
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            // Its own task, so a later change cancels only a wait, never a sync that has begun.
            Task { [weak self] in await self?.sync() }
        }
    }

    func sync() async {
        guard !stopped else { return }
        guard !running else {
            again = true
            return
        }
        running = true
        defer { running = false }
        repeat {
            again = false
            do {
                try await cycle()
            } catch {
                Self.logger.error("Workspaces were not synced: \(error.localizedDescription, privacy: .public)")
                return
            }
        } while again && !stopped
    }

    private func cycle() async throws {
        do {
            try await layouts.refresh()
        } catch {
            // Unsent edits are kept by the account store, so work carries on without the relay
            // once this Mac has synced. The first time needs the real account copy.
            guard state.hasSynced else { throw error }
        }
        guard let layout = await layouts.currentLayout(), !stopped else { return }
        onLayout?(layout)
        if !state.hasSynced { try backUp() }
        if let lineage = layout.lineage, let held = state.lineage, lineage != held {
            // The account was rebuilt from another copy, so what it lacks was not deleted.
            state.known = []
        }
        state.lineage = layout.lineage ?? state.lineage
        excludePlaceholders(accountHasWorkspaces: !layout.workspaces.isEmpty)

        try await push(against: layout)
        guard let latest = await layouts.currentLayout(), !stopped else { return }
        onLayout?(latest)
        // Changed while that was under way: send it before taking the account's copy.
        guard store.snapshot == baseline, snippets.snippets == baselineSnippets else {
            again = true
            return
        }
        var importer = AccountWorkspaceImport(snapshot: store.snapshot, localServerID: server.id, known: state.known)
        importer.snippets = snippets.snippets
        importer.sessions = localSessions(in: store.snapshot)
        importer.sentSessions = state.sentSessions
        if let result = importer.apply(latest) {
            var adopted: [UUID: UUID] = [:]
            for tab in result.workspaces.flatMap(\.allTabs) {
                if let terminal = tab.terminalSession, let session = result.adoptions[terminal.id] {
                    adopted[tab.id.rawValue] = session
                }
            }
            state.applying = Applying(known: result.known, sessions: adopted)
            try write()
            do {
                removals.isApplyingAccount = true
                defer { removals.isApplyingAccount = false }
                try apply(result)
                snippets.replaceFromAccount(result.snippets)
            }
            removals.contentChanged()
            state.known = result.known
            // What was taken over is not ours to send again.
            state.sentSessions.merge(adopted) { _, new in new }
            baseline = store.snapshot
            baselineSnippets = snippets.snippets
        }
        state.hasSynced = true
        try save()
    }

    private func localSessions(in snapshot: WorkspaceStoreSnapshot) -> [UUID: UUID] {
        var result: [UUID: UUID] = [:]
        for tab in snapshot.workspaces.flatMap(\.allTabs) where tab.serverID == nil {
            guard let terminal = tab.terminalSession, let held = sessionID(terminal.id) else { continue }
            result[tab.id.rawValue] = held
        }
        return result
    }

    /// This Mac's sessions that the account has not been told of. One replaced on both sides is
    /// sent only while its shell is still running here.
    private func unsentSessions(in snapshot: WorkspaceStoreSnapshot, against layout: AccountLayout) -> [UUID: UUID] {
        let held = localSessions(in: snapshot)
        let theirs = Dictionary(layout.workspaces.flatMap(\.groups).flatMap(\.tabs).compactMap { tab in
            UUID(uuidString: tab.id).flatMap { id in
                tab.sessionID.flatMap { UUID(uuidString: $0) }.map { (id, $0) }
            }
        }, uniquingKeysWith: { first, _ in first })
        var result: [UUID: UUID] = [:]
        for tab in snapshot.workspaces.flatMap(\.allTabs) {
            let id = tab.id.rawValue
            guard let session = held[id], state.sentSessions[id] != session else { continue }
            if let other = theirs[id], other != session, other != state.sentSessions[id],
               let terminal = tab.terminalSession, !isRunningShell(terminal.id) {
                continue
            }
            result[id] = session
        }
        return result
    }

    private func push(against layout: AccountLayout) async throws {
        let current = store.snapshot
        let entries = snippets.snippets
        let sessions = unsentSessions(in: current, against: layout)
        var changed = Set<UUID>()
        for workspace in current.workspaces where baseline.workspaces.first(where: { $0.id == workspace.id }) != workspace {
            changed.insert(workspace.id.rawValue)
        }
        state.localOnly.subtract(changed)
        let items = AccountDeletionLog.items(of: current, snippets: entries)
        let pending = removals.deleted
        var edit = AccountWorkspacePush(baseline: baseline, current: current, server: server, known: state.known)
        edit.sessions = sessions
        edit.uploads = items.subtracting(state.known).subtracting(state.localOnly)
        edit.baselineSnippets = baselineSnippets
        edit.snippets = entries
        edit.removals = pending
        edit.missing = missing

        var expected = layout
        edit.apply(to: &expected)
        publishBrowserPolicies(in: &expected, workspaces: current.workspaces)
        if expected != layout {
            let prepared = edit
            let policies = Dictionary(current.workspaces.compactMap { workspace in
                browserPolicy.map { (workspace.id.rawValue.uuidString.lowercased(), $0(workspace)) }
            }, uniquingKeysWith: { _, latest in latest })
            let endpointID = clientEndpointID
            try await layouts.edit { layout in
                prepared.apply(to: &layout)
                for index in layout.workspaces.indices {
                    guard let endpointID,
                          let policy = policies[layout.workspaces[index].id.lowercased()] else { continue }
                    layout.workspaces[index].browserPolicies[endpointID] = policy
                }
            }
            await announceSent()
        }
        removals.sent(pending)
        missing = []
        baseline = current
        baselineSnippets = entries
        state.sentSessions.merge(sessions) { _, new in new }
        state.known.formUnion(items.subtracting(state.localOnly))
        // Before anything else can fail: the account holds these now, so removing one from here on
        // has to be remembered even if this first pass never finishes.
        try save()
    }

    private func publishBrowserPolicies(in layout: inout AccountLayout, workspaces: [Workspace]) {
        guard let clientEndpointID, let browserPolicy else { return }
        let policies = Dictionary(workspaces.map { ($0.id.rawValue.uuidString.lowercased(), browserPolicy($0)) },
                                  uniquingKeysWith: { _, latest in latest })
        for index in layout.workspaces.indices {
            guard let policy = policies[layout.workspaces[index].id.lowercased()] else { continue }
            layout.workspaces[index].browserPolicies[clientEndpointID] = policy
        }
    }

    private func announceSent() async {
        do {
            // The edit is only queued; this returns once the account has taken it.
            try await layouts.refresh()
        } catch {
            Self.logger.notice("A workspace change is still waiting to be sent: \(error.localizedDescription, privacy: .public)")
            return
        }
        onSent?(await layouts.currentRevision())
    }

    /// A new store, or one that lost everything, holds one empty workspace nobody made. Joining an
    /// account that has workspaces does not add it to them.
    private func excludePlaceholders(accountHasWorkspaces: Bool) {
        guard !checkedPlaceholders else { return }
        checkedPlaceholders = true
        let report = store.loadReport
        let lost = Self.lostContent(report)
        if lost {
            Self.logger.notice("Workspaces did not load cleanly, so the account copy is taken and nothing is deleted from it")
        }
        guard !state.hasSynced, report.sourceVersion == nil || lost, accountHasWorkspaces,
              store.workspaces.count == 1, let only = store.workspaces.first, only.allTabs.count == 1,
              let tab = only.allTabs.first, tab.customTitle == nil, tab.terminalSession?.agentSession == nil,
              tab.terminalSession != nil else { return }
        state.localOnly = [only.id.rawValue, tab.id.rawValue]
    }

    /// Copies the saved workspaces aside before the account first touches them, and reads the copy
    /// back. Without one there is no sync.
    ///
    /// One copy per account, kept for good: a retry finds it and reuses it, so a sync that keeps
    /// failing can never replace the original with what the store has since become.
    private func backUp() throws {
        let source = store.persistenceURL
        let folder = source.deletingLastPathComponent()
        let accountName = SHA256.hash(data: Data(account.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let prefix = source.lastPathComponent + ".account-backup-\(accountName)-"
        let held = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix(prefix) }
        for name in held where try !Data(contentsOf: folder.appendingPathComponent(name)).isEmpty { return }

        try store.flush()
        let original = try Data(contentsOf: source)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let backup = folder.appendingPathComponent(prefix + formatter.string(from: now()))
        try original.write(to: backup, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        guard try Data(contentsOf: backup) == original else {
            try FileManager.default.removeItem(at: backup)
            throw WorkspaceStoreError.backupFailed(path: backup.path, reason: "The copy did not read back the same.")
        }
    }

    private func save() throws {
        state.agreed = baseline
        state.agreedSnippets = baselineSnippets
        state.applying = nil
        try write()
    }

    private func write() throws {
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: stateFile.path)
    }
}
