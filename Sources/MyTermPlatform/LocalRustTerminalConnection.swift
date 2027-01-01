#if DEBUG || MYTERM_RUST_WORKSPACES
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import MyTermRemote
import os

enum LocalRustTerminalError: LocalizedError {
    case missingServer, launch(String), invalidMessage, disconnected, backpressure, inputQueueFull, server(String)
    case frontendUnavailable, restorePending, missingSession, sessionEnded(String), checkpointUnavailable, controlChanged
    case incompatibleReplay, replayGap
    /// The service was started, or kicked, but has not opened its socket yet. It is only slow, and
    /// this is raised before anything is sent to it, so asking again cannot repeat a launch.
    case serviceNotListening(String)
    case directConfiguration(String), directPeer, directAdmission, directUnavailable, directLocalNetwork
    case directDisconnected, directTimeout

    /// What a pane says while it waits for the server and reconnects by itself. The error's own
    /// text still tells a person who has to act, such as one closing a pane.
    static let serverWaitingMessage = "The MyTerm server is unavailable. This pane reconnects when it's running again. The terminal session may still be running."

    var errorDescription: String? {
        switch self {
        case .missingServer: "The local Rust server is unavailable. Start a new shell explicitly to restart it."
        case .frontendUnavailable: "The MyTerm server is unavailable. Reattach when it is running again. The terminal session may still be running."
        case let .launch(message), let .serviceNotListening(message): "Could not start the local Rust server. \(message)"
        case .invalidMessage: "The local Rust server sent an invalid message."
        case .disconnected: "The local Rust server disconnected. Try reattaching to the saved shell."
        case .backpressure: "The local terminal input queue is full."
        case .inputQueueFull: "The terminal isn't reading input, so this input wasn't sent."
        case let .server(message), let .sessionEnded(message): message
        case .restorePending: "MyTerm is still restoring its saved shells. Reattach in a moment."
        case .missingSession: "The saved shell is no longer running. Start a new shell when you’re ready."
        case .checkpointUnavailable: "The server could not restore this terminal’s state. Its shell was left running."
        case .controlChanged: "Terminal control changed. Refresh and try again."
        case let .directConfiguration(message): message
        case .directPeer: "The direct server did not present its configured TLS identity."
        case .directAdmission: "The direct server did not admit this terminal connection. Check its configuration or try again."
        case .directLocalNetwork: "Allow MyTerm in System Settings under Privacy & Security → Local Network, then try again."
        case .directUnavailable: "The configured direct server is unavailable."
        case .directDisconnected: "The direct server disconnected. Reattach to the saved shell when it is reachable."
        case .directTimeout: "The direct connection stalled. Reattach to the saved shell when it is reachable."
        case .incompatibleReplay: "This MyTerm server cannot resume live terminal output. Use a compatible server and reattach."
        case .replayGap: "MyTerm could not recover all terminal output. Reattach for the current screen if the shell is still running."
        }
    }
}

struct LocalRustTerminalEndpoint: Sendable {
    static let executableName = LocalRustWorkspaceServerLocation.executableName
    static var appIdentifier: String {
        #if MYTERM_RUST_RELEASE_REHEARSAL
        "com.gordonbeeming.myterm.rust-rehearsal"
        #elseif MYTERM_PRODUCTION
        "com.gordonbeeming.myterm"
        #else
        "com.gordonbeeming.myterm.dev"
        #endif
    }

    static var bundledExecutable: URL? {
        guard Bundle.main.bundleIdentifier == appIdentifier,
              let executable = Bundle.main.executableURL?.deletingLastPathComponent()
                .appendingPathComponent(executableName),
              FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return executable
    }

    private static let frontendRecovery = NSLock()
    private static let serviceConnections = DispatchQueue(label: "myterm.rust-terminal.service", qos: .userInitiated)
    let namespace: URL
    let bundledExecutable: URL?
    let socketDirectory: URL
    let serviceLabel: String
    private let allowFrontendRecovery: (@Sendable () -> Bool)?
    private let selectedExecutable: (@Sendable () throws -> URL?)?
    private let location: LocalRustWorkspaceServerLocation
    private let runLaunchctl: @Sendable ([String]) throws -> LaunchResult
    private let launchdSleep: @Sendable (TimeInterval) -> Void
    let job: LocalRustServerJob
    private var serviceLog: URL { job.errorLog }

    init(namespace: URL, bundledExecutable: URL?, handoff: Bool = false,
         allowFrontendRecovery: @escaping @Sendable () -> Bool = { true },
         selectedExecutable: (@Sendable () throws -> URL?)? = nil,
         launchctl: @escaping @Sendable ([String]) throws -> LaunchResult = LocalRustTerminalEndpoint.systemLaunchctl,
         launchdSleep: @escaping @Sendable (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.runLaunchctl = launchctl
        self.launchdSleep = launchdSleep
        self.allowFrontendRecovery = handoff ? allowFrontendRecovery : nil
        self.selectedExecutable = handoff ? selectedExecutable : nil
        self.namespace = namespace
        self.bundledExecutable = bundledExecutable
        location = .init(namespace: namespace, appIdentifier: Self.appIdentifier, handoff: handoff)
        serviceLabel = location.label
        socketDirectory = location.runtime
        // Only a server that hands its shells to a separate owner can be restarted under them.
        job = LocalRustServerJob(location: location, loginStartAllowed: handoff, home: home)
    }

    private func reserveFrontendRegistration() throws -> Int32? {
        guard selectedExecutable != nil else { return nil }
        do { return try location.reserveFrontendRegistration() }
        catch { throw LocalRustTerminalError.frontendUnavailable }
    }

    func connect(starting: Bool) async throws -> LocalRustTerminalConnection {
        try await withCheckedThrowingContinuation { continuation in
            let queue = starting ? Self.serviceConnections : DispatchQueue.global(qos: .userInitiated)
            queue.async {
                continuation.resume(with: Result { try connectOnWorker(starting: starting) })
            }
        }
    }

    static func connect(toSelectedSocket path: String) async throws -> LocalRustTerminalConnection {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    guard let connection = try Self.existingConnection(path, authenticatedPID: { descriptor in
                        try SessionHostServerAuthentication.authenticateInstalledLocalRustPeer(descriptor, ownerUID: getuid())
                    }) else { throw LocalRustTerminalError.frontendUnavailable }
                    return connection
                })
            }
        }
    }

    private func connectOnWorker(starting: Bool) throws -> LocalRustTerminalConnection {
        let verifier = try SessionHostServerAuthentication.localRustTerminalServer()
        let authenticatedPID: (Int32) throws -> pid_t = { descriptor in
            try verifier.authenticateAndIdentify(descriptor)
        }
        try SessionHostSocket.prepareDirectory(socketDirectory)
        let path = socketDirectory.appendingPathComponent(LocalRustWorkspaceServerLocation.socketName).path
        if let connection = try Self.existingConnection(path, authenticatedPID: authenticatedPID) { return connection }
        do {
            let registration = try reserveFrontendRegistration()
            defer { if let registration { close(registration) } }
            if let connection = try Self.existingConnection(path, authenticatedPID: authenticatedPID) { return connection }
            if starting {
                if let allowFrontendRecovery, !allowFrontendRecovery() {
                    throw LocalRustTerminalError.frontendUnavailable
                }
                try startService(path: path, verifier: verifier)
            } else {
                try checkOrRecoverFrontend(path: path, authenticatedPID: authenticatedPID)
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        repeat {
            if let connection = try Self.existingConnection(path, authenticatedPID: authenticatedPID) { return connection }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        guard starting else { throw LocalRustTerminalError.frontendUnavailable }
        throw LocalRustTerminalError.serviceNotListening("The service did not open its local socket. See \(serviceLog.path).")
    }

    private func checkOrRecoverFrontend(path: String, authenticatedPID: (Int32) throws -> pid_t) throws {
        try Self.frontendRecovery.withLock {
            let service = "gui/\(getuid())/\(serviceLabel)"
            let ownerPath = LocalRustWorkspaceServerLocation.ownerSocket(for: URL(fileURLWithPath: path)).path
            let ownerHoldsLock = try SessionHostSocket.ownershipIsHeld(path: ownerPath + ".lock")
            if ownerHoldsLock {
                guard allowFrontendRecovery?() == true else { throw LocalRustTerminalError.frontendUnavailable }
                do { _ = try selectedExecutable?() }
                catch { throw LocalRustTerminalError.frontendUnavailable }
            }
            let registration = try launchctl(["print", service])
            guard !registration.hasRunningProcess else { return }
            if registration.status == 0 && ownerHoldsLock && allowFrontendRecovery?() == true {
                // Recover only this already-registered frontend. Registration changes and
                // instance creation belong to the installer or an explicit launch.
                do { try launchctl(["kickstart", service]).check() }
                catch {
                    Logger(subsystem: Self.appIdentifier, category: "terminal-continuity")
                        .notice("Could not recover the registered terminal server: \(error.localizedDescription, privacy: .public)")
                    throw LocalRustTerminalError.frontendUnavailable
                }
                return
            }
            if ownerHoldsLock { throw LocalRustTerminalError.frontendUnavailable }
            if let probe = try Self.existingConnection(ownerPath, authenticatedPID: authenticatedPID) {
                probe.disconnect()
                throw LocalRustTerminalError.frontendUnavailable
            }
            if registration.status == 0 || registration.output.contains("Could not find service") {
                throw LocalRustTerminalError.missingServer
            }
            try registration.check()
        }
    }

    private static func existingConnection(_ path: String, authenticatedPID: (Int32) throws -> pid_t) throws -> LocalRustTerminalConnection? {
        let descriptor: Int32
        do {
            descriptor = try SessionHostSocket.connect(path: path)
        } catch SessionHostError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
            return nil
        } catch SessionHostError.disconnected {
            return nil
        }
        do {
            let pid = try authenticatedPID(descriptor)
            return LocalRustTerminalConnection(descriptor: descriptor, peerPID: UInt32(pid))
        } catch SessionHostError.disconnected {
            close(descriptor)
            return nil
        } catch {
            close(descriptor)
            throw error
        }
    }

    private func startService(path: String, verifier: SessionHostServerAuthentication) throws {
        try loadService(executable: try stagedExecutable(verifier: verifier), socketPath: path)
    }

    private func stagedExecutable(verifier: SessionHostServerAuthentication) throws -> URL {
        if let selected = try selectedExecutable?() {
            try verifier.validateExecutable(selected)
            return selected
        }
        guard let bundledExecutable else {
            throw LocalRustTerminalError.launch("The terminal server is missing from this app bundle.")
        }
        try SessionHostSocket.prepareDirectory(namespace)
        return try SessionHostInstallation.stableHelper(
            for: bundledExecutable, namespace: namespace, verifier: verifier,
            directoryName: "rust-terminal-servers", executableName: Self.executableName)
    }

    /// Makes the job current for this app before a restart: the helper it runs and the job
    /// definition are brought up to date, reloading the frontend when either differs. A current job
    /// is left alone. A job that is not loaded, such as one a failed reload left behind, is loaded:
    /// the person asked for a restart, so starting the server is the point. A server restarts
    /// itself from the definition launchd holds, so this has to happen before it is asked to.
    func refreshRegistration() throws {
        let verifier = try SessionHostServerAuthentication.localRustTerminalServer()
        try SessionHostSocket.prepareDirectory(socketDirectory)
        let path = socketDirectory.appendingPathComponent(LocalRustWorkspaceServerLocation.socketName).path
        let executable = try stagedExecutable(verifier: verifier)
        guard try loadService(executable: executable, socketPath: path, refreshOnly: true, startingIfAbsent: true) else { return }
        // The frontend is coming back from the reload. The restart request needs it listening.
        let authenticate: (Int32) throws -> pid_t = { try verifier.authenticateAndIdentify($0) }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            if let connection = try Self.existingConnection(path, authenticatedPID: authenticate) {
                connection.disconnect()
                return
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
    }

    /// Starts the frontend job from `executable`, replacing a loaded definition that differs.
    /// With `refreshOnly`, a job that is already current is left as it is, and so is one that is not
    /// loaded unless `startingIfAbsent` says to load it.
    /// - Returns: Whether the job was loaded or reloaded.
    @discardableResult
    func loadService(executable: URL, socketPath path: String, refreshOnly: Bool = false,
                     startingIfAbsent: Bool = false) throws -> Bool {
        let domain = "gui/\(getuid())"
        let service = "\(domain)/\(serviceLabel)"
        let plist = job.file
        let data = try job.definition(executable: executable, socketPath: path,
                                      association: MacServerPermissionIdentity.launchdAssociation(managed: false))
        let registered = try launchctl(["print", service])
        var reloaded = false
        // What launchd has loaded may come from the other location, so that file is compared.
        let loaded = try registered.definitionPath.map { try job.contents(of: URL(fileURLWithPath: $0)) }
        let previous = try job.contents(of: plist)
        if registered.status == 0 {
            // A healthy job from an older release is moved by the updater, which first checks
            // that its session owner answers. A restart someone asked for still reloads it here.
            let older = try job.contents(of: job.runtimeFile)
            if !refreshOnly, registered.hasRunningProcess,
               let current = loaded ?? previous ?? older, job.isFromBeforeLoginStart(current) {
                return false
            }
            if (loaded ?? previous) == data, !registered.hasStaleSpawnType {
                try job.write(data)
                if refreshOnly { return false }
                try launchctl(["kickstart", service]).check()
                return false
            }
            // The new definition is written before the running job is touched, so a write that
            // fails leaves it running.
            // A job loaded as a background daemon is stale even when the file already matches,
            // because an earlier start rewrote the file without reloading.
            // launchd keeps the definition it loaded, and a kickstart or restart starts the server
            // from that copy. A running job with a different definition is reloaded here, so the
            // frontend that comes back has the new settings. A session owner it started with
            // setsid is not part of the job and keeps running.
            try job.write(data)
            try launchctl(["bootout", service]).check()
            reloaded = true
        } else {
            if refreshOnly, !startingIfAbsent { return false }
            try job.write(data)
        }
        let loader = LaunchdJobLoader(run: { [runLaunchctl] arguments in
            let result = try runLaunchctl(arguments)
            return .init(status: result.status, output: result.output)
        }, sleep: launchdSleep)
        do { try loader.bootstrap(domain: domain, plist: plist.path, target: service, afterBootout: reloaded) }
        catch { throw LocalRustTerminalError.launch(error.localizedDescription) }
        return true
    }

    private func launchctl(_ arguments: [String]) throws -> LaunchResult {
        try runLaunchctl(arguments)
    }

    static func systemLaunchctl(_ arguments: [String]) throws -> LaunchResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5), execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit else {
            throw LocalRustTerminalError.launch("launchctl \(arguments[0]) ended before it responded.")
        }
        return LaunchResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    struct LaunchResult: Sendable {
        let status: Int32
        let output: String

        var hasRunningProcess: Bool {
            output.split(separator: "\n").contains { line in
                let prefix = "\tpid = "
                guard line.hasPrefix(prefix), let pid = Int32(line.dropFirst(prefix.count)) else { return false }
                return pid > 1
            }
        }

        /// The file launchd loaded the job from.
        var definitionPath: String? {
            let prefix = "\tpath = "
            return output.split(separator: "\n").first { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
        }

        /// True when launchd printed a spawn type that is not interactive. A job that prints none,
        /// or a format this does not know, is not reloaded on a guess.
        var hasStaleSpawnType: Bool {
            let prefix = "spawn type = "
            guard let line = output.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { $0.hasPrefix(prefix) }) else { return false }
            return !line.dropFirst(prefix.count).hasPrefix("interactive")
        }

        func check() throws {
            guard status == 0 else {
                throw LocalRustTerminalError.launch(output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}

final class LocalRustTerminalConnection: Sendable {
    enum Event: Sendable {
        case ready(serverPID: UInt32, shellPID: UInt32)
        case output(Data)
    }

    private enum Request: UInt8 {
        case start = 1, attach = 2, input = 3, resize = 4
        case workspaceLaunch = 5, workspaceAttach = 6, takeControl = 7
        case checkpointLaunch = 11, checkpointAttach = 12, checkpointApplied = 13
        case stopExisting = 14, readControl = 15
        case capabilities = 16, replayLaunch = 17, replayAttach = 18, resume = 19
        case permissionStatus = 22
        case setRestore = 21
        case restartServer = 23
        case moveNow = 60
    }

    private enum Reply: UInt8 {
        case ready = 0x81, output, ended, control, controlRejected, checkpointBegin, checkpointChunk, geometry
        case capabilities, sequencedOutput, sequencedGeometry, replayEnd
        case permissionStatus = 0x90
        case restartStatus = 0x8d
        case moveNow = 0x93
    }

    struct WorkspaceLaunch: Encodable, Sendable {
        let shell: String
        let arguments: [String]
        let cwd: String
        let environment: [String: String]
        let columns: Int
        let rows: Int
        let cellWidth: UInt16?
        let cellHeight: UInt16?
        let scrollback: Int?
    }

    struct CellPixels: Equatable, Sendable {
        let width: UInt16
        let height: UInt16
    }

    typealias Controller = NativeTerminalWire.Controller

    struct Checkpoint: Sendable {
        let sequence: UInt64
        let bytes: Data
    }

    struct WorkspaceAttachment: Sendable {
        let shellPID: pid_t
        let shellReady: Bool
        let control: Controller
        let checkpoint: Checkpoint?
    }

    enum WorkspaceEvent: Sendable {
        case sequenced(sequence: UInt64, event: SequencedEvent)
        case replayComplete(UInt64)
        case output(Data)
        case geometry(columns: Int, rows: Int, cellPixels: CellPixels?)
        case control(Controller, rejected: Bool)
    }

    enum SequencedEvent: Sendable {
        case output(Data)
        case geometry(columns: Int, rows: Int, cellPixels: CellPixels)
    }

    /// Input that is queued behind earlier writes and not yet picked up by its write. Every access
    /// happens under `writeBudget`'s lock.
    private final class InputBatch: @unchecked Sendable {
        var bytes: [UInt8]
        init(_ bytes: [UInt8]) { self.bytes = bytes }
    }

    /// Geometry waiting for its write. Mutated under `writeBudget`'s lock.
    private final class ResizeSlot: @unchecked Sendable {
        var bytes: Data
        init(_ bytes: Data) { self.bytes = bytes }
    }

    private struct WriteBudget {
        var bytes = 0
        var requests = 0
        /// Input writes queued or still being written to the socket.
        var inputInFlight = 0
        var unacknowledgedInput = false
        /// The batch that further input may still join. It is a reference because closing it must
        /// not lose what the queued write holds.
        var openInput: InputBatch?
        /// The queued resize that a newer one may replace. It stops being replaceable once any other
        /// write is queued behind it, so the newer geometry can't be sent ahead of that write.
        var openResize: ResizeSlot?
    }

    private static let maximumFrameLength = 65_536
    private static let maximumCheckpointLength = 32 * 1_024 * 1_024
    private static let maximumQueuedInputBytes = 4 * 1_024 * 1_024
    private enum Transport: Sendable {
        case local(descriptor: Int32, peerPID: UInt32)
        case direct(DirectRustTerminalStream)
    }

    private let transport: Transport
    private let reads = DispatchQueue(label: "myterm.rust-terminal.output", qos: .userInitiated)
    private let writes = DispatchQueue(label: "myterm.rust-terminal.input", qos: .userInitiated)
    private let writeBudget = OSAllocatedUnfairLock(initialState: WriteBudget())

    init(descriptor: Int32, peerPID: UInt32) {
        transport = .local(descriptor: descriptor, peerPID: peerPID)
    }

    init(direct: DirectRustTerminalStream) {
        transport = .direct(direct)
    }

    deinit {
        if case let .local(descriptor, _) = transport { close(descriptor) }
    }

    private func acceptsServerPID(_ pid: UInt32) -> Bool {
        guard pid_t(exactly: pid).map({ $0 > 1 }) == true else { return false }
        switch transport {
        case let .local(_, peerPID): return pid == peerPID
        case .direct: return true  // The transport authenticates the server certificate.
        }
    }

    func begin(id: UUID, starting: Bool) throws {
        try clearTimeout(SO_SNDTIMEO)
        var uuid = id.uuid
        let bytes = withUnsafeBytes(of: &uuid) { Data($0) }
        guard enqueue(bytes.count, write: { try $0.send(starting ? .start : .attach, bytes: bytes) }) else {
            throw LocalRustTerminalError.backpressure
        }
    }

    func negotiateWorkspaceReplay() async throws {
        try await receive { connection in
            let capability = Data("terminal-replay-v1".utf8)
            try connection.send(.capabilities, bytes: capability)
            let (kind, payload) = try connection.readFrame()
            if kind == .ended,
               [Data("Start or attach to a terminal session first".utf8),
                Data("Incompatible terminal replay capability".utf8)].contains(payload) {
                throw LocalRustTerminalError.incompatibleReplay
            }
            if kind == .ended { throw Self.workspaceFailure(payload) }
            guard kind == .capabilities, payload == capability else {
                throw LocalRustTerminalError.incompatibleReplay
            }
        }
    }

    /// Asks the session owner for the grant its shells get. One request per connection: the server
    /// answers and the caller disconnects.
    func permissionStatus(of permission: SystemPermission, requesting: Bool) async throws -> ServerPermissionAnswer {
        guard let payload = ServerPermissionAnswer.requestPayload(for: permission, requesting: requesting) else {
            throw LocalRustTerminalError.invalidMessage
        }
        return try await receive { connection in
            try connection.send(.permissionStatus, bytes: payload)
            let (kind, reply) = try connection.readFrame()
            switch kind {
            case .permissionStatus: return ServerPermissionAnswer.decode(replyPayload: reply, for: permission)
            case .ended: return ServerPermissionAnswer.decode(replyPayload: Data(), for: permission, endedWith: reply)
            default: throw LocalRustTerminalError.invalidMessage
            }
        }
    }

    /// Asks the session owner to restart itself and its shells. One request per connection: the
    /// server answers with its state after applying the action and the caller disconnects.
    func restartServer(action: ServerRestartAction, ownerPid: UInt32? = nil) async throws -> ServerRestartAnswer {
        let payload = try ServerRestartAnswer.requestPayload(for: action, ownerPid: ownerPid)
        return try await receive { connection in
            try connection.send(.restartServer, bytes: payload)
            let (kind, reply) = try connection.readFrame()
            switch kind {
            case .restartStatus:
                do { return try ServerRestartAnswer.decode(replyPayload: reply) }
                catch { throw LocalRustTerminalError.invalidMessage }
            case .ended:
                if let answer = ServerRestartAnswer.decode(endedWith: reply) { return answer }
                throw Self.workspaceFailure(reply)
            default: throw LocalRustTerminalError.invalidMessage
            }
        }
    }

    /// Asks for sessions and conversations to be moved to the server's current version.
    func moveSessions(_ request: ServerMoveRequest) async throws -> ServerMoveAnswer {
        let payload = try JSONEncoder().encode(request)
        return try await receive { connection in
            try connection.send(.moveNow, bytes: payload)
            // The server looks at each one before it answers, which takes longer than other requests.
            try connection.allowReply(within: 40)
            let (kind, reply) = try connection.readFrame()
            switch kind {
            case .moveNow:
                do { return try JSONDecoder().decode(ServerMoveAnswer.self, from: reply) }
                catch { throw LocalRustTerminalError.invalidMessage }
            // A server from before this request ends the connection instead of answering.
            case .ended: throw ServerMoveUnsupported()
            default: throw LocalRustTerminalError.invalidMessage
            }
        }
    }

    func beginWorkspace(sessionID: UUID, clientID: UUID, launch: WorkspaceLaunch?, checkpoint: Bool = false,
                        replay: Bool = false, resumingAfter: UInt64? = nil) throws {
        var bytes = Self.uuidBytes(sessionID)
        bytes.append(Self.uuidBytes(clientID))
        if let launch { bytes.append(try JSONEncoder().encode(launch)) }
        if let resumingAfter {
            guard replay, launch == nil else { throw LocalRustTerminalError.invalidMessage }
            var sequence = resumingAfter.bigEndian
            withUnsafeBytes(of: &sequence) { bytes.append(contentsOf: $0) }
        }
        guard bytes.count <= Self.maximumFrameLength else {
            throw LocalRustTerminalError.launch("The shell launch settings exceed the local protocol limit.")
        }
        let payload = bytes
        let request: Request
        if resumingAfter != nil {
            request = .resume
        } else if replay {
            request = launch == nil ? .replayAttach : .replayLaunch
        } else {
            switch (launch != nil, checkpoint) {
            case (true, false): request = .workspaceLaunch
            case (false, false): request = .workspaceAttach
            case (true, true): request = .checkpointLaunch
            case (false, true): request = .checkpointAttach
            }
        }
        guard enqueue(payload.count, write: { try $0.send(request, bytes: payload) }) else {
            throw LocalRustTerminalError.backpressure
        }
    }

    func workspaceAttachment(resuming: Bool = false) async throws -> WorkspaceAttachment {
        try await receive { connection in
            let (kind, ready) = try connection.readFrame()
            if kind == .ended { throw Self.workspaceFailure(ready) }
            guard kind == .ready, [8, 9].contains(ready.count),
                  connection.acceptsServerPID(Self.uint32(ready.prefix(4))),
                  let shellPID = pid_t(exactly: Self.uint32(ready.dropFirst(4).prefix(4))), shellPID > 1,
                  ready.count == 8 || ready.last == 1 || ready.last == 3 else { throw LocalRustTerminalError.invalidMessage }

            let (controlKind, control) = try connection.readFrame()
            if controlKind == .ended { throw Self.workspaceFailure(control) }
            guard controlKind == .control else { throw LocalRustTerminalError.invalidMessage }
            let initialControl = try Self.controller(control)
            if resuming && ready.count != 9 { throw LocalRustTerminalError.incompatibleReplay }
            let checkpoint = ready.count == 9 && !resuming ? try connection.readCheckpoint() : nil
            if !resuming { try connection.finishWorkspaceHandshake() }
            return WorkspaceAttachment(shellPID: shellPID, shellReady: ready.count == 9 && ready.last == 3,
                                       control: initialControl, checkpoint: checkpoint)
        }
    }

    func nextWorkspaceEvent() async throws -> WorkspaceEvent {
        try await receive { connection in
            let (kind, data) = try connection.readFrame()
            switch kind {
            case .output where !data.isEmpty:
                return .output(data)
            case .geometry:
                let (columns, rows, pixels) = try Self.geometry(data)
                return .geometry(columns: columns, rows: rows, cellPixels: pixels)
            case .sequencedOutput where data.count > 8:
                return .sequenced(sequence: Self.uint64(data.prefix(8)), event: .output(Data(data.dropFirst(8))))
            case .sequencedGeometry where data.count == 16:
                let (columns, rows, pixels) = try Self.geometry(Data(data.dropFirst(8)))
                guard let pixels else { throw LocalRustTerminalError.invalidMessage }
                return .sequenced(sequence: Self.uint64(data.prefix(8)),
                                  event: .geometry(columns: columns, rows: rows, cellPixels: pixels))
            case .replayEnd where data.count == 8:
                try connection.finishWorkspaceHandshake()
                return .replayComplete(Self.uint64(data))
            case .control, .controlRejected:
                return .control(try Self.controller(data), rejected: kind == .controlRejected)
            case .ended:
                throw Self.workspaceFailure(data)
            default:
                throw LocalRustTerminalError.invalidMessage
            }
        }
    }

    func takeWorkspaceControl(observed: Controller) throws {
        var revision = observed.revision.bigEndian
        var payload = observed.owner.map(Self.uuidBytes) ?? Data(count: 16)
        withUnsafeBytes(of: &revision) { payload.append(contentsOf: $0) }
        let bytes = payload
        guard enqueue(bytes.count, write: { try $0.send(.takeControl, bytes: bytes) }) else {
            throw LocalRustTerminalError.backpressure
        }
    }

    func acknowledgeWorkspaceCheckpoint(sequence: UInt64) throws {
        var sequence = sequence.bigEndian
        let bytes = withUnsafeBytes(of: &sequence) { Data($0) }
        guard enqueue(bytes.count, write: { try $0.send(.checkpointApplied, bytes: bytes) }) else {
            throw LocalRustTerminalError.backpressure
        }
    }

    func workspaceControl(sessionID: UUID, clientID: UUID) async throws -> Controller {
        try await receive { connection in
            let bytes = Self.uuidBytes(sessionID) + Self.uuidBytes(clientID)
            try connection.send(.readControl, bytes: bytes)
            let (kind, payload) = try connection.readFrame()
            if kind == .ended { throw Self.workspaceFailure(payload) }
            guard kind == .control else { throw LocalRustTerminalError.invalidMessage }
            return try Self.controller(payload)
        }
    }

    func stopExistingWorkspace(sessionID: UUID, clientID: UUID, observed: Controller) async throws {
        try await receive { connection in
            var bytes = Self.uuidBytes(sessionID) + Self.uuidBytes(clientID)
            bytes.append(observed.owner.map(Self.uuidBytes) ?? Data(count: 16))
            var revision = observed.revision.bigEndian
            withUnsafeBytes(of: &revision) { bytes.append(contentsOf: $0) }
            try connection.send(.stopExisting, bytes: bytes)
            let (kind, payload) = try connection.readFrame()
            guard kind == .ended else { throw LocalRustTerminalError.invalidMessage }
            guard payload == Data("Terminal session stopped".utf8) else { throw Self.workspaceFailure(payload) }
        }
    }

    /// Asks the server to keep a command that brings this pane's work back if the shell is lost.
    /// Returns false for a server that does not save panes. Such a server answers any request it
    /// does not know the way it answers one sent before an attachment, which is how an older
    /// pairing is told apart from a real failure.
    func saveWorkspaceRestore(sessionID: UUID, clientID: UUID, command: String?, directory: URL?,
                              runNow: Bool = false, retry: Bool = false, revision: UInt64 = 0,
                              rearm: String? = nil) async throws -> RestoreOutcome {
        let settings = try JSONEncoder().encode(
            RestoreSettings(command: command, directory: directory?.path, run: runNow ? true : nil,
                            retry: retry ? true : nil, revision: revision, rearm: rearm))
        return try await receive { connection in
            try connection.send(.setRestore, bytes: Self.uuidBytes(sessionID) + Self.uuidBytes(clientID) + settings)
            let (kind, payload) = try connection.readFrame()
            guard kind == .ended else { throw LocalRustTerminalError.invalidMessage }
            if payload == Data("Terminal restore saved".utf8) { return .saved }
            if payload == Data("Terminal restore completed".utf8) { return .completed }
            if payload == Data("Start or attach to a terminal session first".utf8)
                || payload == Data("This server does not save terminal sessions".utf8) { return .unsupported }
            throw Self.workspaceFailure(payload)
        }
    }

    enum RestoreOutcome: Sendable, Equatable {
        case saved
        /// The server does not save panes, so the app restarts a lost shell itself.
        case unsupported
        /// The command already ran to a clean finish on the server, which the app may not have
        /// heard, so there is no conversation left to resume.
        case completed
    }


    private struct RestoreSettings: Encodable {
        let command: String?
        let directory: String?
        let run: Bool?
        /// Only sent when true: a server that predates it refuses a request with a field it does not know.
        let retry: Bool?
        let revision: UInt64
        /// Names the agent run the command belongs to. A run that already finished is not
        /// started again by a repeat of its own name, and a new name is a new decision.
        let rearm: String?
    }

    private static func workspaceFailure(_ data: Data) -> LocalRustTerminalError {
        let message = String(decoding: data, as: UTF8.self)
        if message == "No live terminal session matches this identifier" { return .missingSession }
        // Saved panes are waiting for the server to restore them. They are not gone, so nothing
        // may start a replacement for them.
        if message == "Terminal restore is unavailable. Try again shortly." { return .restorePending }
        if message == "Terminal output continuity is unavailable" { return .replayGap }
        if message == "Local terminal output fell behind. Reattach to continue." { return .disconnected }

        if message == "Terminal control changed. Refresh and try again." { return .controlChanged }
        if message == "Terminal session stopped" || message == "Terminal session failed" || message.hasPrefix("Terminal shell ended (") {
            return .sessionEnded(message)
        }
        return .server(message)
    }

    private static func uuidBytes(_ uuid: UUID) -> Data {
        var bytes = uuid.uuid
        return withUnsafeBytes(of: &bytes) { Data($0) }
    }

    private static func geometry(_ data: Data) throws -> (Int, Int, CellPixels?) {
        guard data.count == 4 || data.count == 8 else { throw LocalRustTerminalError.invalidMessage }
        let columns = Int(uint32(data.prefix(2)))
        let rows = Int(uint32(data.dropFirst(2).prefix(2)))
        guard (2...1_024).contains(columns), (1...1_024).contains(rows),
              columns * rows <= SessionHostGeometry.maximumCellsPerBuffer else {
            throw LocalRustTerminalError.invalidMessage
        }
        if data.count == 4 { return (columns, rows, nil) }
        let width = UInt16(uint32(data.dropFirst(4).prefix(2)))
        let height = UInt16(uint32(data.suffix(2)))
        guard width > 0, height > 0 else { throw LocalRustTerminalError.invalidMessage }
        return (columns, rows, .init(width: width, height: height))
    }

    private func finishWorkspaceHandshake() throws {
        try clearTimeout(SO_RCVTIMEO)
        try clearTimeout(SO_SNDTIMEO)
    }

    private static func uint64(_ bytes: Data) -> UInt64 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    private static func controller(_ data: Data) throws -> Controller {
        do { return try NativeTerminalWire.controller(data) }
        catch { throw LocalRustTerminalError.invalidMessage }
    }

    private func readCheckpoint() throws -> Checkpoint {
        let (kind, header) = try readFrame()
        if kind == .ended { throw Self.workspaceFailure(header) }
        guard kind == .checkpointBegin, header.count == 12 else { throw LocalRustTerminalError.invalidMessage }
        let sequence = Self.uint64(header.prefix(8))
        let size = Int(Self.uint32(header.suffix(4)))
        guard (1...Self.maximumCheckpointLength).contains(size) else { throw LocalRustTerminalError.invalidMessage }
        var bytes = Data()
        bytes.reserveCapacity(size)
        while bytes.count < size {
            let (chunk, data) = try readFrame()
            guard chunk == .checkpointChunk, !data.isEmpty, data.count <= size - bytes.count else {
                throw LocalRustTerminalError.invalidMessage
            }
            bytes.append(data)
        }
        return Checkpoint(sequence: sequence, bytes: bytes)
    }

    private func receive<Value: Sendable>(
        _ read: @escaping @Sendable (LocalRustTerminalConnection) throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            reads.async {
                continuation.resume(with: Result { try read(self) })
            }
        }
    }

    func sendInput(_ data: ArraySlice<UInt8>) -> Bool {
        guard !data.isEmpty else { return true }
        // Input that arrives while earlier input still waits joins that write, so a burst of key
        // events costs one request and only the byte budget bounds it.
        enum Outcome { case joined, opened(InputBatch), refused }
        let outcome = writeBudget.withLock { budget -> Outcome in
            guard data.count <= Self.maximumQueuedInputBytes - budget.bytes else { return .refused }
            if let open = budget.openInput {
                open.bytes.append(contentsOf: data)
                budget.bytes += data.count
                return .joined
            }
            guard budget.requests < 64 else { return .refused }
            let batch = InputBatch(Array(data))
            budget.requests += 1
            budget.bytes += data.count
            budget.inputInFlight += 1
            budget.unacknowledgedInput = true
            budget.openInput = batch
            budget.openResize = nil
            return .opened(batch)
        }
        switch outcome {
        case .refused: return false
        case .joined: return true
        case let .opened(batch):
            writes.async {
                let taken = self.writeBudget.withLock { budget -> [UInt8] in
                    if budget.openInput === batch { budget.openInput = nil }
                    let taken = batch.bytes
                    batch.bytes = []
                    return taken
                }
                defer {
                    self.writeBudget.withLock { budget in
                        budget.requests -= 1
                        budget.bytes -= taken.count
                        budget.inputInFlight -= 1
                    }
                }
                do {
                    var cursor = taken.startIndex
                    while cursor < taken.endIndex {
                        let end = taken.index(cursor, offsetBy: min(Self.maximumFrameLength, taken.endIndex - cursor))
                        try self.send(.input, bytes: Data(taken[cursor..<end]))
                        cursor = end
                    }
                } catch { self.disconnect() }
            }
            return true
        }
    }

    func resize(columns: Int, rows: Int, cellPixels: CellPixels? = nil) {
        let size = SessionHostGeometry.fit(columns: columns, rows: rows)
        var dimensions = [UInt16(size.columns).bigEndian, UInt16(size.rows).bigEndian]
        if let cellPixels {
            dimensions.append(contentsOf: [cellPixels.width.bigEndian, cellPixels.height.bigEndian])
        }
        let bytes = dimensions.withUnsafeBytes { Data($0) }
        // Keep space for the latest geometry even if a paste has filled the input budget.
        let scheduled = writeBudget.withLock { budget -> ResizeSlot? in
            if let open = budget.openResize {
                open.bytes = bytes
                return nil
            }
            let slot = ResizeSlot(bytes)
            budget.openResize = slot
            // Input typed after this point must not join a write queued before the resize.
            budget.openInput = nil
            return slot
        }
        guard let slot = scheduled else { return }
        writes.async {
            let resize = self.writeBudget.withLock { budget -> Data in
                if budget.openResize === slot { budget.openResize = nil }
                return slot.bytes
            }
            do { try self.send(.resize, bytes: resize) }
            catch { self.disconnect() }
        }
    }

    func disconnect() {
        switch transport {
        case let .local(descriptor, _): shutdown(descriptor, SHUT_RDWR)
        case let .direct(stream): stream.disconnect()
        }
    }

    func disconnectWithUnacknowledgedInput() -> Bool {
        // A successful write only confirms that the frontend socket accepted the bytes.
        let uncertain = writeBudget.withLock { $0.unacknowledgedInput }
        disconnect()
        return uncertain
    }

    // Read one frame per request. If SwiftTerm is still applying output, the
    // socket supplies backpressure instead of building an application queue.
    func nextEvent(expectingReady: Bool) async throws -> Event {
        try await withCheckedThrowingContinuation { continuation in
            reads.async {
                continuation.resume(with: Result { try self.readEvent(expectingReady: expectingReady) })
            }
        }
    }

    private func enqueue(_ size: Int, write: @escaping @Sendable (LocalRustTerminalConnection) throws -> Void) -> Bool {
        let reserved = writeBudget.withLock { budget in
            guard budget.requests < 64, size <= Self.maximumQueuedInputBytes - budget.bytes else { return false }
            budget.requests += 1
            budget.bytes += size
            // Input and geometry queued before this frame must stay before it.
            budget.openInput = nil
            budget.openResize = nil
            return true
        }
        guard reserved else { return false }
        writes.async {
            defer {
                self.writeBudget.withLock { budget in
                    budget.requests -= 1
                    budget.bytes -= size
                }
            }
            do { try write(self) }
            catch { self.disconnect() }
        }
        return true
    }

    private func send(_ request: Request, bytes: Data) throws {
        var length = UInt32(bytes.count).bigEndian
        var frame = Data([request.rawValue])
        withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
        frame.append(bytes)
        let descriptor: Int32
        switch transport {
        case let .local(socket, _): descriptor = socket
        case let .direct(stream): return try stream.write(frame)
        }
        try frame.withUnsafeBytes { pointer in
            guard let base = pointer.baseAddress else { throw LocalRustTerminalError.invalidMessage }
            var offset = 0
            while offset < pointer.count {
                let size = Darwin.write(descriptor, base.advanced(by: offset), pointer.count - offset)
                if size < 0, errno == EINTR { continue }
                guard size > 0 else { throw LocalRustTerminalError.disconnected }
                offset += size
            }
        }
    }

    private func readEvent(expectingReady: Bool) throws -> Event {
        let (kind, payload) = try readFrame()
        switch kind {
        case .ready where expectingReady && payload.count == 8:
            let serverPID = Self.uint32(payload.prefix(4))
            let shellPID = Self.uint32(payload.suffix(4))
            guard acceptsServerPID(serverPID), shellPID > 1 else { throw LocalRustTerminalError.invalidMessage }
            try clearTimeout(SO_RCVTIMEO)
            return .ready(serverPID: serverPID, shellPID: shellPID)
        case .output where !expectingReady:
            // The protocol has no input acknowledgement. Output that arrives once every input write
            // has left this process shows the frontend kept serving the pane after taking that
            // input, so a later disconnect has nothing of the user's left in doubt. Without this the
            // flag stayed set from the first keystroke, and every reconnect warned about lost input.
            writeBudget.withLock { budget in
                if budget.inputInFlight == 0 { budget.unacknowledgedInput = false }
            }
            return .output(payload)
        case .ended:
            throw LocalRustTerminalError.server(String(decoding: payload, as: UTF8.self))
        default:
            throw LocalRustTerminalError.invalidMessage
        }
    }

    private func readFrame() throws -> (Reply, Data) {
        let header = try read(exactly: 5)
        guard let decoded = try? NativeTerminalWire.frameHeader(header), let reply = Reply(rawValue: decoded.kind) else {
            throw LocalRustTerminalError.invalidMessage
        }
        return (reply, try read(exactly: decoded.length))
    }

    private func allowReply(within seconds: Int) throws {
        guard case let .local(descriptor, _) = transport else { return }
        var limit = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit,
                         socklen_t(MemoryLayout.size(ofValue: limit))) == 0 else {
            throw SessionHostError.system("set socket timeout", errno)
        }
    }

    private func clearTimeout(_ option: Int32) throws {
        guard case let .local(descriptor, _) = transport else { return }
        var unlimited = timeval()
        guard setsockopt(descriptor, SOL_SOCKET, option, &unlimited,
                         socklen_t(MemoryLayout.size(ofValue: unlimited))) == 0 else {
            throw SessionHostError.system("clear socket timeout", errno)
        }
    }

    private static func uint32(_ bytes: Data) -> UInt32 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private func read(exactly count: Int) throws -> Data {
        let descriptor: Int32
        switch transport {
        case let .local(socket, _): descriptor = socket
        case let .direct(stream): return try stream.read(exactly: count)
        }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { pointer in
            guard let base = pointer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let size = Darwin.read(descriptor, base.advanced(by: offset), count - offset)
                if size < 0, errno == EINTR { continue }
                guard size > 0 else { throw LocalRustTerminalError.disconnected }
                offset += size
            }
        }
        return data
    }
}
#endif
