#if DEBUG || MYTERM_RUST_WORKSPACES
import Foundation
import Darwin
import MyTermContinuity
import MyTermCore
import Observation
import os

/// A workspace’s saved shell belongs to its local server. Launch and recovery use that same authority.
@MainActor
public final class LocalRustWorkspaceTerminalEngine: TerminalEngine {
    public static var bundledExecutable: URL? { LocalRustTerminalEndpoint.bundledExecutable }
    /// The startup job of the server that owns this profile's workspaces.
    public static func serverJob(namespace: URL) -> LocalRustServerJob {
        LocalRustServerJob(location: .init(namespace: namespace, appIdentifier: LocalRustTerminalEndpoint.appIdentifier))
    }
    private let backend: LocalRustWorkspaceBackend

    public init(namespace: URL, executable: URL?, selectedSocketPath: String? = nil,
                selectedRestoreDirectory: URL? = nil,
                allowBundledFrontendRecovery: @escaping @Sendable () -> Bool = { true },
                selectedBundledExecutable: (@Sendable () throws -> URL?)? = nil) {
        let route = selectedSocketPath.map(LocalRustWorkspaceBackend.HandoffRoute.selected) ?? .bundled
        // An installed server keeps its own job definition current. This engine stages its helper
        // and writes the job itself, so a restart has to refresh both first.
        let refreshJob: @Sendable () throws -> Void = {
            try LocalRustTerminalEndpoint(namespace: namespace, bundledExecutable: executable,
                handoff: true, allowFrontendRecovery: allowBundledFrontendRecovery,
                selectedExecutable: selectedBundledExecutable).refreshRegistration()
        }
        let refresh: (@Sendable () throws -> Void)? = selectedSocketPath == nil && selectedBundledExecutable == nil
            ? refreshJob : nil
        backend = LocalRustWorkspaceBackend(namespace: namespace, newRoute: route,
                                            selectedRestoreDirectory: selectedRestoreDirectory,
                                            refreshRegistration: refresh) { route, starting in
            switch route {
            case .selected(let path):
                return try await LocalRustTerminalEndpoint.connect(toSelectedSocket: path)
            case .bundled, nil:
                return try await LocalRustTerminalEndpoint(namespace: namespace, bundledExecutable: executable,
                    handoff: route != nil, allowFrontendRecovery: allowBundledFrontendRecovery,
                    selectedExecutable: selectedBundledExecutable).connect(starting: starting)
            }
        }
    }

    init(namespace: URL, connect: @escaping LocalRustWorkspaceBackend.Connect) {
        backend = LocalRustWorkspaceBackend(namespace: namespace, connect: connect)
    }

    init(backend: LocalRustWorkspaceBackend) {
        self.backend = backend
    }

    public func makeSession(configuration: TerminalSessionConfiguration) throws -> any TerminalProcessSession {
        guard let paneID = configuration.continuityIdentifier else {
            throw TerminalSessionFailure(message: "A local Rust terminal must belong to a saved workspace pane.")
        }
        let session = try SwiftTermTerminalSession(configuration: configuration)
        session.useRustWorkspaceBackend(backend, paneID: paneID)
        return session
    }

    public func hasSavedSelection(paneID: UUID) throws -> Bool {
        try backend.selection(paneID: paneID) != nil
    }

    /// The server's session for a pane, which is how its restart reports name it.
    public func serverSessionID(paneID: UUID) throws -> UUID? {
        try backend.selection(paneID: paneID)?.sessionID
    }

    /// Points a new pane at a session this server already holds, so it attaches rather than
    /// launching another shell. A pane that already has a session keeps it.
    public func adoptServerSession(paneID: UUID, sessionID: UUID) throws {
        try backend.adoptSession(paneID: paneID, sessionID: sessionID)
    }

    public func stopExisting(paneID: UUID, beforeStopping: (@MainActor () throws -> Void)? = nil) async throws {
        try await backend.stopExisting(paneID: paneID, beforeStopping: beforeStopping)
    }

    public func checkServerForNewSessions() async throws {
        try await backend.checkServerForNewSessions()
    }

    /// Reads and requests privacy grants from the running server, the identity shells inherit.
    public var permissionProbe: any ServerPermissionProbing { backend.permissionProbe }

    /// Asks the running server to restart itself and its shells.
    public var serverRestarter: any ServerRestarting { backend.serverRestarter }
}

@MainActor
@Observable
public final class LocalRustWorkspaceRecovery {
    public enum Action: Equatable {
        case reattach, startNewShell, retryStartup, takeControl
    }

    public internal(set) var action: Action?

    /// True while the pane is waiting for the server to answer again so it can reattach by itself.
    public internal(set) var isWaitingForServer = false

    /// True while a close that has not yet finished holds this pane's recovery, so asking to
    /// reconnect would be refused.
    public internal(set) var isHeldByClose = false
}

@MainActor
final class LocalRustWorkspaceBackend {
    typealias Connect = @Sendable (_ starting: Bool) async throws -> LocalRustTerminalConnection

    enum HandoffRoute: Codable, Equatable, Hashable, Sendable {
        case bundled
        case selected(String)
    }

    struct Selection: Codable, Equatable, Sendable {
        let sessionID: UUID
        let clientID: UUID
        // Saved selections without a route still belong to the pre-handoff profile socket.
        let route: HandoffRoute?

        init(sessionID: UUID, clientID: UUID, route: HandoffRoute? = nil) {
            self.sessionID = sessionID
            self.clientID = clientID
            self.route = route
        }
    }

    static var usesCheckpointProtocol: Bool {
        #if MYTERM_WEZTERM_CHECKPOINT
        true
        #else
        false
        #endif
    }

    private let connectToRoute: @Sendable (HandoffRoute?, Bool) async throws -> LocalRustTerminalConnection
    private let namespace: URL
    private let newRoute: HandoffRoute?

    /// Where an installed server keeps its saved panes. Its owner reads close markers from there.
    private let selectedRestoreDirectory: URL?

    private let refreshRegistration: (@Sendable () throws -> Void)?

    init(namespace: URL, newRoute: HandoffRoute?, selectedRestoreDirectory: URL? = nil,
         refreshRegistration: (@Sendable () throws -> Void)? = nil,
         connectToRoute: @escaping @Sendable (HandoffRoute?, Bool) async throws -> LocalRustTerminalConnection) {
        self.namespace = namespace
        self.newRoute = newRoute
        self.selectedRestoreDirectory = selectedRestoreDirectory
        self.refreshRegistration = refreshRegistration
        self.connectToRoute = connectToRoute
    }

    convenience init(namespace: URL, connect: @escaping Connect) {
        self.init(namespace: namespace, newRoute: nil) { _, starting in try await connect(starting) }
    }

    func connect(_ selection: Selection, starting: Bool) async throws -> LocalRustTerminalConnection {
        let connection = try await connectToRoute(selection.route, starting)
        serverAnswered(route: selection.route)
        drainPendingStopsSoon()
        return connection
    }

    // MARK: Waiting for the server

    /// First pause between probes of a server that is not answering, doubling up to the maximum.
    /// Settable so tests do not wait in real time.
    var initialProbeDelay: Duration = .milliseconds(500)
    var maximumProbeDelay: Duration = .seconds(10)

    private struct Waiter {
        let continuation: CheckedContinuation<Void, Error>
        /// A pane that was connected sees a restarting server as briefly missing, not as never there.
        let toleratesMissingServer: Bool
    }

    /// One per server route, however many panes wait on it: thirty panes must not mean thirty
    /// launchd lookups a tick.
    private final class Probe {
        var waiters = [UUID: Waiter]()
        var task: Task<Void, Never>?
        var sleep: Task<Void, Error>?
    }

    private var probes = [HandoffRoute?: Probe]()

    var waitingCallerCount: Int { probes.values.reduce(0) { $0 + $1.waiters.count } }

    /// True once a probe has failed and is pausing before its next attempt, which is the moment a
    /// nudge has something to cut short.
    var isProbeSleeping: Bool { probes.values.contains { $0.sleep != nil } }

    func waitUntilServerReachable(toleratingMissingServer: Bool = false) async throws {
        try await waitUntilServerReachable(route: newRoute, toleratingMissingServer: toleratingMissingServer)
    }

    /// Returns once the server answers a connection, however long that takes. Cancelling the caller
    /// stops its wait, and the last one out stops the probe. A server that refuses this app, or
    /// cannot replay, will not change by waiting: that ends the wait and is thrown, so the pane
    /// falls back to asking the person.
    func waitUntilServerReachable(route: HandoffRoute?, toleratingMissingServer: Bool = false) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let probe = probes[route] ?? Probe()
                probe.waiters[id] = Waiter(continuation: continuation, toleratesMissingServer: toleratingMissingServer)
                if probes[route] == nil {
                    probes[route] = probe
                    probe.task = Task { @MainActor [self, probe] in await runProbe(route: route, probe: probe) }
                }
            }
        } onCancel: {
            Task { @MainActor [self] in cancelWaiter(id, route: route) }
        }
    }

    /// Makes the next probe attempt now instead of when the current pause ends.
    func nudgeServerProbe() {
        for probe in probes.values { probe.sleep?.cancel() }
    }

    /// `probe` is this run's own entry. A run that was cancelled while its connection was in flight
    /// finishes later, and by then the route may belong to a newer probe it must not touch.
    private func runProbe(route: HandoffRoute?, probe: Probe) async {
        var delay = initialProbeDelay
        while probes[route] === probe, !probe.waiters.isEmpty, !Task.isCancelled {
            do {
                let connection = try await connectToRoute(route, false)
                connection.disconnect()
                guard probes[route] === probe else { return }
                serverAnswered(route: route)
                return
            } catch is CancellationError {
                return
            } catch {
                guard probes[route] === probe else { return }
                switch error {
                case LocalRustTerminalError.server, LocalRustTerminalError.incompatibleReplay,
                     SessionHostError.untrustedHost, SessionHostError.untrustedController,
                     SessionHostError.insecureDirectory, SessionHostError.incompatibleVersion,
                     SessionHostError.invalidPath:
                    // Signing, ownership and protocol failures are permanent. Waiting would only
                    // promise a reconnect that cannot happen, so the pane has to say why.
                    endWait(route: route, throwing: error)
                    return
                case LocalRustTerminalError.missingServer:
                    // No server is registered, which waiting will not change. The pane's own attach
                    // already knows what to do about that (start the server, or replace a lost
                    // shell), so it is woken to run it. A pane that was connected sees this as a
                    // restart in progress and keeps waiting.
                    wakeWaiters(route: route) { !$0.toleratesMissingServer }
                default:
                    break
                }
                Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                    .trace("The terminal server is not answering yet: \(error.localizedDescription, privacy: .public)")
            }
            guard probes[route] === probe, !probe.waiters.isEmpty else { return }
            // Nudging cancels only this pause. The attempt that follows is the answer to the nudge.
            let pause = delay
            let sleep = Task { try await Task.sleep(for: pause) }
            probe.sleep = sleep
            _ = await sleep.result
            if probes[route] === probe { probe.sleep = nil }
            delay = min(maximumProbeDelay, delay * 2)
        }
    }

    /// A working connection settles every wait on that route, whether it was the probe's or a pane's.
    private func serverAnswered(route: HandoffRoute?) {
        guard let probe = probes.removeValue(forKey: route) else { return }
        probe.task?.cancel()
        probe.sleep?.cancel()
        for waiter in probe.waiters.values { waiter.continuation.resume() }
    }

    private func endWait(route: HandoffRoute?, throwing error: Error) {
        guard let probe = probes.removeValue(forKey: route) else { return }
        probe.task?.cancel()
        probe.sleep?.cancel()
        for waiter in probe.waiters.values { waiter.continuation.resume(throwing: error) }
    }

    /// Resumes the waiters the filter picks, and stops the probe if nobody is left.
    private func wakeWaiters(route: HandoffRoute?, where picked: (Waiter) -> Bool) {
        guard let probe = probes[route] else { return }
        for (id, waiter) in probe.waiters where picked(waiter) {
            probe.waiters[id] = nil
            waiter.continuation.resume()
        }
        if probe.waiters.isEmpty { stopProbe(route: route) }
    }

    private func cancelWaiter(_ id: UUID, route: HandoffRoute?) {
        guard let probe = probes[route], let waiter = probe.waiters.removeValue(forKey: id) else { return }
        waiter.continuation.resume(throwing: CancellationError())
        if probe.waiters.isEmpty { stopProbe(route: route) }
    }

    private func stopProbe(route: HandoffRoute?) {
        guard let probe = probes.removeValue(forKey: route) else { return }
        probe.task?.cancel()
        probe.sleep?.cancel()
    }

    /// Any working connection is a chance to finish a stop that had to wait for the server.
    private func drainPendingStopsSoon() {
        guard !drainingPendingStops,
              ((try? FileManager.default.contentsOfDirectory(atPath: pendingStopDirectory.path)) ?? []).isEmpty == false
        else { return }
        Task { @MainActor [self] in await completePendingStops() }
    }

    private var drainingPendingStops = false

    nonisolated var permissionProbe: any ServerPermissionProbing {
        let connectToRoute = connectToRoute
        let newRoute = newRoute
        return LocalRustServerPermissionProbe { try await connectToRoute(newRoute, false) }
    }

    nonisolated var serverRestarter: any ServerRestarting {
        let connectToRoute = connectToRoute
        let newRoute = newRoute
        return LocalRustServerRestarter(connect: { try await connectToRoute(newRoute, false) },
                                        refreshRegistration: refreshRegistration)
    }

    func checkServerForNewSessions() async throws {
        let connection = try await connectToRoute(newRoute, true)
        defer { connection.disconnect() }
        if newRoute != nil {
            do { try await connection.negotiateWorkspaceReplay() }
            catch LocalRustTerminalError.incompatibleReplay { throw LocalRustTerminalError.incompatibleReplay }
            catch {
                // The server did start, and with it whatever panes it restores. That it cannot be
                // spoken to yet is a reason to wait, not to replace what it brought back.
                throw LocalRustTerminalError.restorePending
            }
        }
        await completePendingStops()
    }

    /// A pane closed while its server was down is still saved there, and the server brings it back
    /// when it starts. The stop is remembered and sent once the server is reachable again.
    private var pendingStopDirectory: URL { namespace.appendingPathComponent("pending-stops", isDirectory: true) }

    private static func markerName(_ id: UUID) -> String {
        withUnsafeBytes(of: id.uuid) { $0.map { String(format: "%02x", $0) }.joined() }
    }

    /// The close markers of the server that owns the pane, which is not always the bundled one.
    /// An installed server whose directory the app was not told has no place the app can leave a
    /// marker, and relies on the recorded stop alone.
    func closedMarkerDirectory(for route: HandoffRoute?) -> URL? {
        switch route {
        case .selected:
            selectedRestoreDirectory?.appendingPathComponent("closed", isDirectory: true)
        case .bundled, nil:
            namespace.resolvingSymlinksInPath().appendingPathComponent("restore-state/closed", isDirectory: true)
        }
    }

    private func recordPendingStop(_ selection: Selection, paneID: UUID) throws {
        // The owner reads these before it restores anything, so a server that starts next does not
        // bring the pane back even if no client connects before it does.
        if let directory = closedMarkerDirectory(for: selection.route) {
            try SessionHostSocket.prepareDirectory(directory.deletingLastPathComponent())
            try SessionHostSocket.prepareDirectory(directory)
            try Data().write(to: directory.appendingPathComponent(Self.markerName(selection.sessionID)),
                             options: .atomic)
        }
        try SessionHostSocket.prepareDirectory(pendingStopDirectory)
        try JSONEncoder().encode(selection)
            .write(to: pendingStopDirectory.appendingPathComponent(paneID.uuidString + ".json"), options: .atomic)
    }

    func completePendingStops() async {
        guard !drainingPendingStops else { return }
        drainingPendingStops = true
        defer { drainingPendingStops = false }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: pendingStopDirectory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            do {
                let selection = try JSONDecoder().decode(Selection.self, from: Data(contentsOf: file))
                let marker = closedMarkerDirectory(for: selection.route)?
                    .appendingPathComponent(Self.markerName(selection.sessionID))
                do {
                    try await stop(selection, observed: nil, beforeStopping: nil)
                    // The owner confirmed it, so the marker has nothing left to do.
                    if let marker { try? FileManager.default.removeItem(at: marker) }
                } catch LocalRustTerminalError.missingSession {
                    // Only the owner removes a marker, once the close is saved. While it is still
                    // there, "no such session" may only mean the owner has not read it yet, so the
                    // stop stays recorded.
                    if let marker, FileManager.default.fileExists(atPath: marker.path) { continue }
                }
                try FileManager.default.removeItem(at: file)
            } catch {
                // The server is still down or busy. The stop stays recorded for the next connection.
                Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                    .trace("A pending terminal stop could not be sent yet: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func selection(paneID: UUID) throws -> Selection? {
        do {
            return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionURL(paneID: paneID)))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// Record the attempt before contacting the service. If the app quits before the reply,
    /// it can use the same identity to check for the existing shell after restart.
    func recordLaunch(paneID: UUID, replacing previous: Selection?) throws -> Selection {
        try SessionHostSocket.prepareDirectory(namespace)
        let lock = try SessionHostSocket.acquireOwnership(path: selectionLockPath(paneID: paneID))
        defer { close(lock) }
        guard try selection(paneID: paneID) == previous else {
            throw LocalRustTerminalError.controlChanged
        }
        let selection = Selection(sessionID: UUID(), clientID: previous?.clientID ?? UUID(), route: newRoute)
        try JSONEncoder().encode(selection).write(to: selectionURL(paneID: paneID), options: .atomic)
        return selection
    }

    func adoptSession(paneID: UUID, sessionID: UUID) throws {
        try SessionHostSocket.prepareDirectory(namespace)
        let lock = try SessionHostSocket.acquireOwnership(path: selectionLockPath(paneID: paneID))
        defer { close(lock) }
        guard try selection(paneID: paneID) == nil else { return }
        let adopted = Selection(sessionID: sessionID, clientID: UUID(), route: newRoute)
        try JSONEncoder().encode(adopted).write(to: selectionURL(paneID: paneID), options: .atomic)
    }

    /// The server keeps this for the pane's shell, so a restart can bring the work back without a
    /// client. False means the server could not take it and the app must do the restart itself.
    func saveRestore(selection: Selection, command: String?, directory: URL?, runNow: Bool = false,
                     retry: Bool = false, revision: UInt64 = 0, rearm: String? = nil) async throws -> LocalRustTerminalConnection.RestoreOutcome {
        let connection = try await connect(selection, starting: false)
        defer { connection.disconnect() }
        return try await connection.saveWorkspaceRestore(
            sessionID: selection.sessionID, clientID: selection.clientID, command: command, directory: directory,
            runNow: runNow, retry: retry, revision: revision, rearm: rearm)
    }

    /// Panes whose close or stop is under way. A launch that would otherwise begin for one of them
    /// must not, since the stop may already have decided there is nothing to stop.
    private var stoppingPaneIDs = Set<UUID>()

    func isStopping(paneID: UUID) -> Bool { stoppingPaneIDs.contains(paneID) }

    func stopExisting(paneID: UUID, observed: LocalRustTerminalConnection.Controller? = nil,
                      beforeStopping: (@MainActor () throws -> Void)? = nil) async throws {
        stoppingPaneIDs.insert(paneID)
        defer { stoppingPaneIDs.remove(paneID) }
        guard let selection = try selection(paneID: paneID) else { return }
        do {
            do {
                try await stop(selection, observed: observed, beforeStopping: beforeStopping)
            } catch LocalRustTerminalError.controlChanged where observed != nil {
                try await stop(selection, observed: nil, beforeStopping: beforeStopping)
            }
        } catch LocalRustTerminalError.missingServer, LocalRustTerminalError.restorePending {
            // With no server running nothing is holding this session now, and one that is still
            // restoring its panes cannot say whether it has this one. Either way a server that
            // restores later would bring the pane back, so the close is recorded durably before
            // the selection is removed.
            try recordPendingStop(selection, paneID: paneID)
        } catch LocalRustTerminalError.missingSession {
            // The live daemon has no session with this identity.
        }
        let lock = try SessionHostSocket.acquireOwnership(path: selectionLockPath(paneID: paneID))
        defer { close(lock) }
        guard try self.selection(paneID: paneID) == selection else { return }
        try FileManager.default.removeItem(at: selectionURL(paneID: paneID))
    }

    private func stop(_ selection: Selection, observed: LocalRustTerminalConnection.Controller?,
                      beforeStopping: (@MainActor () throws -> Void)?) async throws {
        let controller: LocalRustTerminalConnection.Controller
        let metadataConnection: LocalRustTerminalConnection?
        if let observed {
            controller = observed
            metadataConnection = nil
        } else {
            let connection = try await connect(selection, starting: false)
            metadataConnection = connection
            if selection.route != nil || Self.usesCheckpointProtocol {
                controller = try await connection.workspaceControl(sessionID: selection.sessionID, clientID: selection.clientID)
            } else {
                try connection.beginWorkspace(sessionID: selection.sessionID, clientID: selection.clientID, launch: nil)
                controller = try await connection.workspaceAttachment().control
            }
        }
        defer { metadataConnection?.disconnect() }
        guard controller.owner == selection.clientID else {
            throw TerminalSessionFailure(message: "The terminal is controlled by another client.")
        }
        let stopConnection = try await connect(selection, starting: false)
        defer { stopConnection.disconnect() }
        try beforeStopping?()
        try await stopConnection.stopExistingWorkspace(sessionID: selection.sessionID, clientID: selection.clientID,
                                                        observed: controller)
    }

    private func selectionURL(paneID: UUID) -> URL {
        namespace.appendingPathComponent(paneID.uuidString + ".json")
    }

    private func selectionLockPath(paneID: UUID) -> String {
        selectionURL(paneID: paneID).path + ".lock"
    }
}
#endif
