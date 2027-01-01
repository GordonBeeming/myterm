import Foundation
import MyTermCore
import MyTermPlatform
import MyTermUI
import Observation
import os

/// The app's one link to its server's conversations, shared by every conversation pane, and the
/// view model each pane keeps for as long as it exists.
@MainActor
@Observable
final class ConversationCoordinator {
    private(set) var session: ConversationSession?
    /// The server is running but never answered as a conversation host.
    private(set) var serverNeedsUpdate = false
    /// The setting is being turned on and the server has not answered yet.
    var isEnabling = false
    /// Finished conversations already seen, keyed by ID with the summary's `updatedAt`.
    private(set) var readConversations: [String: String]
    /// Counts panes that have made their view model, for what must notice one arriving.
    private(set) var modelsGeneration = 0
    /// Entries saved by an earlier run, whose `updatedAt` has yet to be checked against the server.
    @ObservationIgnored private var unverifiedReads: Set<String>

    @ObservationIgnored let server: (any ConversationServer)?
    @ObservationIgnored let memory: ConversationMemoryStore
    /// Set for a server reached through the account, which has no files or process here.
    @ObservationIgnored private let remote: (@MainActor () -> RemoteConversationLink?)?
    @ObservationIgnored private var closeRemote: (@Sendable () -> Void)?
    @ObservationIgnored var connectTimeout: Duration = .seconds(10)
    /// How long a Companion's attach waits for the host to describe a conversation.
    @ObservationIgnored var lookupTimeout: Duration = .seconds(10)
    @ObservationIgnored private var transport: (any ConversationTransport)?
    @ObservationIgnored private var fixtureTransport: (any ConversationTransport)?
    @ObservationIgnored private var models: [PaneID: ConversationViewModel] = [:]

    init(server: (any ConversationServer)?, memory: ConversationMemoryStore,
         remote: (@MainActor () -> RemoteConversationLink?)? = nil) {
        self.server = server
        self.remote = remote
        self.memory = memory
        let read = memory.readConversations()
        readConversations = read
        unverifiedReads = Set(read.keys)
    }

    /// Reading quietens a finished turn, as it does a terminal's. A question stays until answered.
    func unreadState(for conversationID: String) -> ConversationState? {
        guard let state = state(for: conversationID) else { return nil }
        return state.agentActivity == .finished && readConversations[conversationID] != nil ? nil : state
    }

    func markRead(_ conversationID: String) {
        guard state(for: conversationID)?.agentActivity == .finished,
              readConversations[conversationID] == nil else { return }
        readConversations[conversationID] = summary(for: conversationID)?.updatedAt ?? ""
        saveReadConversations()
    }

    /// Forgets a read once its conversation moves on, so the next finish shows again.
    func refreshReadConversations() {
        var read = readConversations
        for (id, seenAt) in readConversations {
            guard let state = state(for: id) else { continue }
            let updatedAt = summary(for: id)?.updatedAt
            if state.agentActivity != .finished {
                read[id] = nil
                unverifiedReads.remove(id)
            } else if let updatedAt {
                // A different time on an earlier run's entry is a turn nobody has seen.
                let finishedSince = unverifiedReads.remove(id) != nil && updatedAt != seenAt
                read[id] = finishedSince ? nil : updatedAt
            }
        }
        guard read != readConversations else { return }
        readConversations = read
        saveReadConversations()
    }

    private func saveReadConversations() {
        guard !usesFixture else { return }
        do {
            try memory.saveReadConversations(readConversations)
        } catch {
            Self.log("Could not remember which conversations were read: \(error.localizedDescription)")
        }
    }

    func recordUsed() {
        guard !usesFixture, !memory.hasUsedConversations else { return }
        do {
            try memory.recordConversationsUsed()
        } catch {
            Self.log("Could not remember that conversations were used: \(error.localizedDescription)")
        }
    }

    var usesFixture: Bool { fixtureTransport != nil }
    var isAvailable: Bool { server != nil || remote != nil || fixtureTransport != nil }

    /// Stands a transport in for the server, for screenshots and tests.
    func use(_ transport: any ConversationTransport) {
        stop()
        fixtureTransport = transport
    }

    @discardableResult
    func start() -> ConversationSession {
        if let session { return session }
        let link = fixtureTransport == nil ? remote?() : nil
        closeRemote = link?.close
        let transport: any ConversationTransport = fixtureTransport ?? link?.transport ?? server?.makeTransport()
            ?? UnavailableConversationTransport()
        let session = ConversationSession(
            transport: transport,
            client: ConversationClientInfo(name: DeviceName.current ?? "Mac", kind: .mac))
        self.transport = transport
        self.session = session
        session.start()
        clearUpdateNoticeWhenReady(session)
        Task {
            // Asked before the hello is answered, this records the wish and the session repeats
            // it once it is connected, so the throw here is expected.
            do { try await session.watchList(true) } catch ConversationSessionError.notConnected {
            } catch {
                Self.log("Could not watch the conversation list: \(error.localizedDescription)")
            }
        }
        return session
    }

    /// A server that was slow, or has since been updated, answers later.
    private func clearUpdateNoticeWhenReady(_ session: ConversationSession) {
        withObservationTracking {
            _ = session.connection
        } onChange: { [weak self, weak session] in
            Task { @MainActor in
                guard let self, let session, self.session === session else { return }
                if case .ready = session.connection { self.setServerNeedsUpdate(false) }
                self.clearUpdateNoticeWhenReady(session)
            }
        }
    }

    func stop() {
        for model in models.values { model.shutDown() }
        session?.stop()
        (transport as? ConversationSocketTransport)?.close()
        closeRemote?()
        closeRemote = nil
        session = nil
        transport = nil
        models = [:]
    }

    /// Starts the server, writes what the host reads and turns the host on.
    func prepareServer(setupScript: String) async throws {
        guard let server, fixtureTransport == nil else { return }
        try await server.ensureRunning()
        try server.files.writeSetupScript(setupScript)
        try server.files.enable()
    }

    /// Whether the host answered within the time allowed.
    func waitForHost() async -> Bool {
        let session = start()
        let clock = ContinuousClock()
        let deadline = clock.now + connectTimeout
        while clock.now < deadline {
            switch session.connection {
            case .ready:
                setServerNeedsUpdate(false)
                return true
            case .failed:
                setServerNeedsUpdate(true)
                return false
            case .connecting, .disconnected:
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
            }
        }
        // Silence is not proof of an old server: a login shell and agent probes can take this long.
        return false
    }

    private func setServerNeedsUpdate(_ needsUpdate: Bool) {
        serverNeedsUpdate = needsUpdate
        for model in models.values { model.serverNeedsUpdate = needsUpdate }
    }

    /// A setting changed what the server offers, and each open conversation asked only once.
    func refreshOptions() {
        for model in models.values {
            Task { await model.refreshOptions() }
        }
    }

    func setUnifiedSkillTrigger(_ isOn: Bool) {
        for model in models.values { model.unifiedSkillTrigger = isOn }
    }

    func setUsesReadingWidth(_ isOn: Bool) {
        for model in models.values { model.usesReadingWidth = isOn }
    }

    func model(for paneID: PaneID) -> ConversationViewModel? {
        models[paneID]
    }

    func keep(_ model: ConversationViewModel, for paneID: PaneID) {
        model.serverNeedsUpdate = serverNeedsUpdate
        models[paneID] = model
        // Later, because a pane makes its model while SwiftUI is drawing it.
        Task { [weak self] in self?.modelsGeneration &+= 1 }
    }

    func release(_ paneID: PaneID) {
        guard let model = models.removeValue(forKey: paneID) else { return }
        // A send still waiting on the person would otherwise keep the model alive for ever.
        model.shutDown()
        guard let id = model.conversationID, let session, !models.values.contains(where: { $0.conversationID == id }) else { return }
        Task { await session.close(id) }
    }

    /// Stops everything the conversation runs on its server.
    func end(_ conversationID: String) async throws {
        let session = start()
        if case .ready = session.connection {} else if await !waitForHost() {
            throw ConversationSessionError.notConnected
        }
        try await session.end(conversationID)
    }

    func summary(for conversationID: String) -> ConversationSummary? {
        session?.conversations.first { $0.id == conversationID }
    }

    /// The transcript's own state is newer than the list's while a pane follows the conversation.
    func state(for conversationID: String) -> ConversationState? {
        guard let session else { return nil }
        if session.liveConversations.contains(conversationID) {
            return session.timelines[conversationID]?.state
        }
        return summary(for: conversationID)?.state
    }

    static func log(_ message: String) {
        Logger(subsystem: "com.gordonbeeming.myterm", category: "conversations")
            .notice("\(message, privacy: .public)")
    }
}

/// For a build with no MyTerm server to talk to: it never connects.
private struct UnavailableConversationTransport: ConversationTransport {
    let isRelayed = false
    var events: AsyncStream<ConversationTransportEvent> {
        AsyncStream { $0.finish() }
    }

    func send(_ frame: ConversationFrame) async throws {
        throw ConversationSessionError.notConnected
    }
}
