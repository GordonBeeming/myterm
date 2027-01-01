import Darwin
import Foundation
import MyTermContinuity
import MyTermCore

struct MacServerSupervisor {
    struct Peers {
        var frontend: pid_t?
        /// The supervised owner, which has the instance's own socket names.
        var first: pid_t?
        /// Owners a frontend started beside it, for sessions of a newer build, oldest first. The
        /// supervised one leaves once it is empty, so any of these alone is a running server.
        var beside: [pid_t] = []
        /// The owner with the instance's own names is one started beside the supervised one, which
        /// left. It holds that one's lock, so the supervised job cannot run until it exits.
        var firstIsBeside = false
        var supervisedOwnerCannotStart: Bool { first == nil ? !beside.isEmpty : firstIsBeside }
        /// The oldest stays the same while newer owners come and go beside it.
        var owner: pid_t? { first ?? beside.first }
        var running: Bool { frontend != nil || owner != nil }
    }

    /// The server's own limit on owners beside the first.
    static let ownerSlots = 1...8

    let paths: MacServerManager.Paths
    /// Stands in for connecting to a server socket, which only a signed server answers.
    var probe: ((URL) throws -> pid_t?)?
    let launchctl: ([String]) throws -> Data
    private let verifyManager: (URL) throws -> Void
    private let launchdSleep: (TimeInterval) -> Void

    init(_ paths: MacServerManager.Paths, launchctl: @escaping ([String]) throws -> Data,
         launchdSleep: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
         verifyManager: @escaping (URL) throws -> Void = {
#if MYTERM_TEST_SERVER_MANAGER
             try MacServerTestHook.verifyExecutable($0)
#else
             try MacServerProvenance.verifyExecutable($0, identifier: MacServerProvenance.managerIdentifier)
#endif
         }) {
        self.paths = paths
        self.launchctl = launchctl
        self.launchdSleep = launchdSleep
        self.verifyManager = verifyManager
    }

    static func systemLaunchctl(_ arguments: [String]) throws -> Data {
#if MYTERM_TEST_SERVER_MANAGER
        try ApplicationUpdate.runOutput(MacServerTestHook.launchctl, arguments, timeout: 15)
#else
        try ApplicationUpdate.runOutput("/bin/launchctl", arguments, timeout: 5)
#endif
    }

    private var ownerSocket: URL { LocalRustWorkspaceServerLocation.ownerSocket(for: paths.publicSocket) }

    private var preflightSocket: URL { LocalRustWorkspaceServerLocation.preflightSocket(for: paths.publicSocket) }

    private func ownerPeer() throws -> pid_t? {
        if let owner = try peer(preflightSocket) { return owner }
        return try peer(ownerSocket)
    }

    func peers() throws -> Peers {
        guard try MacServerFiles.exists(paths.runtime) else { return .init() }
        try MacServerFiles.check(paths.runtime, owner: paths.owner.uid, type: S_IFDIR, forbidden: 0o077)
        let first = try ownerPeer()
        // After the supervised owner leaves, a numbered one also answers on the original names until
        // it exits. It is one process, and is counted as the first.
        let numbered = try besidePeers()
        return Peers(frontend: try peer(paths.publicSocket), first: first, beside: numbered.filter { $0 != first },
                     firstIsBeside: first.map(numbered.contains) ?? false)
    }

    func ownerReport(_ peers: Peers, restoreDirectory: URL, selectedVersion: String) -> MacServerOwnerReport {
        MacServerOwnerReport(restoreDirectory: restoreDirectory,
                             running: (peers.first.map { [$0] } ?? []) + peers.beside,
                             selectedVersion: selectedVersion,
                             executable: { URL(fileURLWithPath: try processPath($0)) })
    }

    private func besidePeers() throws -> [pid_t] {
        try Self.ownerSlots.compactMap(slotPeer).compactMap { pid in
            try processStart(pid).map { (pid: pid, start: $0) }
        }.sorted { ($0.start.seconds, $0.start.microseconds) < ($1.start.seconds, $1.start.microseconds) }.map(\.pid)
    }

    private func slotSocket(_ socket: URL, _ slot: Int) -> URL {
        socket.deletingLastPathComponent().appendingPathComponent("\(socket.lastPathComponent)-\(slot)")
    }

    private func slotPeer(_ slot: Int) throws -> pid_t? {
        if let owner = try peer(slotSocket(preflightSocket, slot)) { return owner }
        return try peer(slotSocket(ownerSocket, slot))
    }

    /// An owner whose sockets are gone still holds its lock, and its sessions with it.
    private func slotIsHeld() throws -> Bool {
        try Self.ownerSlots.contains { slot in
            try SessionHostSocket.ownershipIsHeld(path: slotSocket(ownerSocket, slot).path + ".lock", ownerUID: paths.owner.uid)
        }
    }

    private func peer(_ url: URL) throws -> pid_t? {
        if let probe { return try probe(url) }
        for attempt in 0..<6 {
            do { return try probePeer(url) }
            catch SessionHostError.disconnected where attempt < 5 {
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        throw SessionHostError.disconnected
    }

    private func probePeer(_ url: URL) throws -> pid_t? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw SessionHostError.system("inspect the server socket", code)
        }
        guard info.st_uid == paths.owner.uid, info.st_mode & S_IFMT == S_IFSOCK,
              info.st_mode & 0o077 == 0 else { throw SessionHostError.insecureDirectory }
        let fd: Int32
        do {
            fd = try SessionHostSocket.connect(path: url.path, ownerUID: paths.owner.uid)
        } catch SessionHostError.system("connect", let code) where code == ENOENT || code == ECONNREFUSED {
            return nil
        }
        defer { close(fd) }
        let pid = try SessionHostServerAuthentication.authenticateInstalledLocalRustPeer(fd, ownerUID: paths.owner.uid)
        let executable: String
        do { executable = try processPath(pid) }
        catch SessionHostError.system("identify the running server payload", let code) where code == ESRCH || code == ENOENT {
            return nil
        }
        let location = URL(fileURLWithPath: executable)
        guard isInstalledServer(location) || isLegacyBundledTool(location) else {
            throw MacServerError("A different server installation answered on this instance’s socket. Resolve the socket ownership before proceeding.")
        }
        return pid
    }

    func activationRuntime(startup: MacServerManager.Startup, enabled: Bool,
                           restarting: Bool = false) -> MacServerActivation.Runtime {
        .init(observe: activationPeers, ownerHasExited: { owner in
            let current = try processStart(owner.pid, requireOwner: false)
            return current?.seconds != owner.startSeconds || current?.microseconds != owner.startMicroseconds
        }, preflight: preflight,
              select: { try replaceFrontend(with: $0, replacing: $1, owner: $2, startup: startup, enabled: enabled,
                                            restarting: restarting) },
              retireColdJobs: { try retireColdJobs($0, $1, startup: startup) })
    }

    private func activationPeers() throws -> MacServerActivation.Live {
        let peers = try peers()
        // Without the first owner, one beside it still means sessions are live: not a cold start.
        if peers.owner == nil,
           try SessionHostSocket.ownershipIsHeld(path: ownerSocket.path + ".lock", ownerUID: paths.owner.uid)
            || slotIsHeld() {
            throw MacServerError("The session owner still holds this instance. Keep it running and check server status.")
        }
        let frontend = try peers.frontend.map { URL(fileURLWithPath: try processPath($0)) }
        let owner: MacServerActivation.Owner?
        if let pid = peers.owner, let start = try processStart(pid) {
            owner = .init(pid: pid, startSeconds: start.seconds, startMicroseconds: start.microseconds)
        } else {
            owner = nil
        }
        let ownerExecutable = try peers.owner.map { URL(fileURLWithPath: try processPath($0)) }
        return .init(frontend: frontend, owner: owner, ownerExecutable: ownerExecutable)
    }

    private func preflight(_ generation: MacServerActivation.Generation, owner: MacServerActivation.Owner) throws {
        let current = try activationPeers()
        guard current.owner == owner else {
            throw MacServerError("The original session owner is unavailable. Keep it running and check server status.")
        }
        let ownerBinary = URL(fileURLWithPath: try processPath(owner.pid))
        let managedOwner = paths.managed ? paths.owner.uid : nil
        try Self.requireSessionOwner(ownerBinary, managedOwner: managedOwner)
        try Self.requireSessionOwner(generation.executable, managedOwner: managedOwner)
        let probeOwner = try peer(preflightSocket)
        let preflightSupported: Bool
        do {
            let capabilities = try Self.runAsOwner(generation.executable, ["--activation-capabilities"], managedOwner: managedOwner)
            guard capabilities == Data("frontend-preflight-v1\n".utf8) else {
                throw MacServerError("This release cannot preflight the live session owner. Choose a compatible verified release.")
            }
            preflightSupported = true
        } catch let error as ApplicationUpdateError {
            // Earlier signed v1 handles an unknown single argument as a socket path.
            // Timeouts and broken newer binaries must fail before touching the live frontend.
            guard error.localizedDescription.hasSuffix("MyTerm local terminal: An absolute local terminal socket path is required\n") else {
                throw error
            }
            preflightSupported = false
        }
        if preflightSupported, let probeOwner {
            guard probeOwner == owner.pid else {
                throw MacServerError("A different session owner answered the preflight socket. Check server status and retry.")
            }
            let output = try Self.runAsOwner(generation.executable, ["--activation-probe", paths.publicSocket.path],
                                             managedOwner: managedOwner)
            guard output == Data("session-owner-v1 \(owner.pid)\n".utf8) else {
                throw MacServerError("The verified frontend could not confirm the original session owner. Check server status and retry.")
            }
        }
        guard try activationPeers().owner == owner else {
            throw MacServerError("The original session owner changed during the compatibility check.")
        }
    }

    private func replaceFrontend(with next: MacServerActivation.Generation, replacing previous: MacServerActivation.Generation,
                                 owner: MacServerActivation.Owner, startup: MacServerManager.Startup, enabled: Bool,
                                 restarting: Bool) throws {
        let original = try peers()
        guard try activationPeers().owner == owner else {
            throw MacServerError("The original session owner changed before the frontend could switch.")
        }
        let role: Role = startup == .manual ? .foreground : .frontend
        let launchDomain = domain(for: role)
        _ = try launchctl(["print", launchDomain])
        let registration = paths.plist(enabled ? startup : .manual, label: role.label(in: paths))
        if !restarting, let pid = original.frontend,
           try MacServerFiles.samePath(processPath(pid), next.executable.path) { return }
        let start = try original.frontend.flatMap { try processStart($0) }
        if let pid = original.frontend {
            guard try MacServerFiles.samePath(processPath(pid), previous.executable.path) else {
                throw MacServerError("Another frontend is serving this instance. Check its startup registration.")
            }
        }
        if try registered(role) {
            if try MacServerFiles.exists(registration) { try validateRegistration(registration, role: role) }
            try launch(["bootout", target(role)])
        } else if let pid = original.frontend, let start, try processStart(pid) == start {
            guard kill(pid, SIGTERM) == 0 || errno == ESRCH else {
                throw MacServerFiles.system("replace the authenticated frontend")
            }
        }
        if let pid = original.frontend, let start {
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while try processStart(pid) == start {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw MacServerError("The old frontend did not release the instance. Check its startup registration and retry.")
                }
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        guard try activationPeers().owner == owner else {
            throw MacServerError("The original session owner changed while replacing the frontend.")
        }
        let arguments: [String]
        if let manifest = next.manifest, paths.bundledNamespace == nil {
            let manager = MacServerProvenance.manager(beside: next.executable)
            arguments = try [manager.path, "--service-entry"] + entryArguments(executable: next.executable, manifest: manifest, role: role)
        } else {
            arguments = [next.executable.path, paths.publicSocket.path]
        }
        try writeRegistration(registration, arguments: arguments, role: role, persist: enabled)
        try launch(["bootstrap", launchDomain, registration.path])
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let live = try activationPeers()
            guard live.owner == owner else {
                throw MacServerError("The original session owner changed while checking frontend readiness.")
            }
            if next.matches(live.frontend) { return }
            Thread.sleep(forTimeInterval: 0.025)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw MacServerError("The replacement frontend did not become ready.")
    }

    enum Role: String {
        case foreground, frontend, owner, updates

        func label(in paths: MacServerManager.Paths) -> String {
            switch self {
            case .owner: paths.label + ".session-owner"
            case .updates: paths.label + ".updates"
            case .foreground, .frontend: paths.label
            }
        }
    }

    /// The session owner outlives updates, so launchd can keep an older manager loaded and let it
    /// restart the owner from this definition. That manager only accepts a server beside itself.
    /// The owner entry therefore names the standalone copy, and a manager that knows the bundle
    /// switches to it when it starts the owner.
    func entryArguments(executable: URL, manifest: MacServerProvenance.Manifest, role: Role) throws -> [String] {
        // Only an unattended owner is restarted by a manager that reads this file from disk. A login
        // owner's loaded manager keeps the arguments it started with, so it names the candidate.
        let program = role == .owner && paths.managed
            ? try MacServerProvenance.standaloneServer(beside: executable) ?? executable : executable
        return [program.path, paths.publicSocket.path, paths.state.path, String(paths.owner.uid),
         manifest.serverDigest(for: program), role.rawValue, paths.managed ? "keychain" : "file", manifest.managerSHA256]
    }

    static func runEntry(_ arguments: [String]) throws {
        guard arguments.count == 8, let uid = uid_t(arguments[3]), uid != 0, uid == geteuid(),
              arguments[0].hasPrefix("/"), arguments[1].hasPrefix("/"), arguments[2].hasPrefix("/"),
              arguments[4].wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let role = Role(rawValue: arguments[5]), role != .updates, ["file", "keychain"].contains(arguments[6]),
              arguments[7].wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw MacServerError("The service entry must run under the configured non-root server owner.")
        }
        let registeredExecutable = URL(fileURLWithPath: arguments[0])
        let socket = URL(fileURLWithPath: arguments[1])
        let state = URL(fileURLWithPath: arguments[2])
        let fileKeysAllowed = arguments[6] == "file"
        let payloadOwner: uid_t = fileKeysAllowed ? uid : 0
        let payloadMode: mode_t = fileKeysAllowed ? 0o700 : 0o755
        guard let manager = Bundle.main.executableURL else {
            throw MacServerError("The installed server manager path could not be verified.")
        }
        try MacServerFiles.payload(manager, owner: payloadOwner, mode: payloadMode)
        guard try ApplicationUpdate.digest(manager) == arguments[7] else {
            throw MacServerError("The installed manager has changed. Run repair --action payload from the original release.")
        }
        let executable: URL
        if role == .owner, !fileKeysAllowed {
            let paths = try MacServerManager.managedOwnerPaths(state: state, socket: socket, uid: uid)
            executable = try MacServerSupervisor(paths, launchctl: systemLaunchctl).selectedManagedOwnerExecutable()
        } else if role == .owner, let generation = try MacServerManager.selectedLoginOwnerStartup(
            state: state, registered: registeredExecutable, uid: uid
        ) {
            executable = generation.executable
        } else {
            executable = registeredExecutable
            try MacServerFiles.payload(executable, owner: payloadOwner, mode: payloadMode)
#if MYTERM_TEST_SERVER_MANAGER
            try MacServerTestHook.verifyExecutable(executable)
#else
            try MacServerProvenance.verifyExecutable(executable, identifier: MacServerProvenance.serverIdentifier)
#endif
            guard try ApplicationUpdate.digest(executable) == arguments[4] else {
                throw MacServerError("The installed server payload has changed. Run repair --action payload.")
            }
        }
        try MacServerFiles.check(state, owner: uid, type: S_IFDIR, forbidden: 0o077)
        try checkCredentials(in: state, server: executable, fileKeysAllowed: fileKeysAllowed)
        try MacServerFiles.directory(socket.deletingLastPathComponent(), owner: uid, group: getegid())
        // The account is read from beside this folder. It must be this instance's even when `run`
        // is typed in a shell that carries another server's value, as a MyTerm pane can.
        guard setenv("MYTERM_RESTORE_DIRECTORY", state.appendingPathComponent("restore").path, 1) == 0 else {
            throw MacServerFiles.system("choose where saved panes are kept")
        }
        if role == .frontend {
            guard setenv("MYTERM_REQUIRE_EXTERNAL_SESSION_OWNER", "1", 1) == 0 else {
                throw MacServerFiles.system("require the supervised session owner")
            }
        } else {
            unsetenv("MYTERM_REQUIRE_EXTERNAL_SESSION_OWNER")
        }
        // Match the desktop command line. launchd supervises the session owner in
        // a separate job so updating the frontend does not terminate it.
        try executable.path.withCString { program in
            try socket.path.withCString { path in
                try "session-owner".withCString { owner in
                    var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: program)]
                    if role == .owner { argv.append(UnsafeMutablePointer(mutating: owner)) }
                    argv.append(UnsafeMutablePointer(mutating: path))
                    argv.append(nil)
                    _ = execv(program, &argv)
                    throw MacServerFiles.system("run the verified server")
                }
            }
        }
    }

    /// What the release says about retiring a session owner. This is a separate command from
    /// `--service-capabilities`, whose exact output every shipped release is checked against.
    static func ownerRetireCapabilities(of server: URL, managedOwner: uid_t?) throws -> String {
        let output = try runAsOwner(server, ["--owner-retire-capabilities"], managedOwner: managedOwner)
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func requireSessionOwner(_ server: URL, managedOwner: uid_t?) throws {
        let output: Data
        do {
            output = try runAsOwner(server, ["--service-capabilities"], managedOwner: managedOwner)
        } catch {
            throw MacServerError("This release could not confirm session owner support. Install a verified release that supports supervised startup and retry.")
        }
        guard output == Data("session-owner-v1\n".utf8) else {
            throw MacServerError("This release does not support a supervised session owner. Use a compatible verified release for login or unattended startup.")
        }
    }

    private static func runAsOwner(_ server: URL, _ arguments: [String], managedOwner: uid_t?) throws -> Data {
        if let managedOwner {
            return try ApplicationUpdate.runOutput("/usr/bin/sudo",
                ["-n", "-u", "#\(managedOwner)", "--", server.path] + arguments, timeout: 5)
        }
        return try ApplicationUpdate.runOutput(server.path, arguments, timeout: 5)
    }

    static func checkCredentials(in state: URL, server: URL, fileKeysAllowed: Bool) throws {
        let enrolled = try ["provisioned-account.json", "prepared-server.json", "server-signing.key",
                            "account.json", "pending-account.json", "authority-signing.key"].contains {
            try MacServerFiles.exists(state.appendingPathComponent($0))
        }
        guard enrolled else { return }
        guard fileKeysAllowed else {
            throw MacServerError("Enrollment keys require supported noninteractive Keychain access for unattended startup. Preserve the state and use a personal server instance until those keys can be provisioned.")
        }
        do {
            try ApplicationUpdate.run(server.path, ["enrollment", "key-access", state.path], timeout: 10)
        } catch {
            throw MacServerError("Saved enrollment is incomplete or its original key cannot be read. Finish the original enrollment or restore its key, then run repair --action credentials.")
        }
    }

    private func roles(_ startup: MacServerManager.Startup) -> [Role] {
        startup == .manual ? [.foreground] : [.owner, .frontend]
    }

    private func domain(for role: Role) -> String {
        guard !paths.managed, paths.bundledNamespace == nil, role == .foreground || role == .updates else { return paths.domain }
        // Manual foreground mode also runs over SSH without an Aqua login.
        if (try? launchctl(["print", paths.domain])) != nil { return paths.domain }
        return "user/\(paths.owner.uid)"
    }

    private func target(_ role: Role) -> String { "\(domain(for: role))/\(role.label(in: paths))" }

    func start(executable: URL, manifest: MacServerProvenance.Manifest, startup: MacServerManager.Startup,
               persist: Bool, enable: Bool, requireCandidateOwner: Bool = false) throws {
        if let pid = try peers().frontend {
            guard try MacServerFiles.samePath(processPath(pid), executable.path) else {
                throw MacServerError("A different server generation is running. Use the staged updater to switch releases.")
            }
        }
        let manager = MacServerProvenance.manager(beside: executable)
        for role in roles(startup) {
            let running = try peers()
            // A manual foreground server, and an older supervised live owner, already own the socket.
            if !persist, role == .foreground, running.frontend != nil { continue }
            if enable { try launch(["enable", target(role)]) }
            let plist = paths.plist(persist ? startup : .manual, label: role.label(in: paths))
            let arguments = try [manager.path, "--service-entry"] + entryArguments(executable: executable, manifest: manifest, role: role)
            let active = role == .owner ? running.owner : running.frontend
            var registered = try registeredJob(role)
            // With only an owner beside it alive, the supervised one left because it was empty.
            // Its definition is rewritten for the next boot, and it is not started before then:
            // launchd would retry a job that can never take the lock.
            if role == .owner, running.supervisedOwnerCannotStart {
                try writeRegistration(plist, arguments: arguments, role: role, persist: persist)
                continue
            }
            if let loaded = registered, active == nil, loaded.process == nil {
                if role == .owner,
                   try SessionHostSocket.ownershipIsHeld(path: ownerSocket.path + ".lock", ownerUID: paths.owner.uid) {
                    throw MacServerError("The session owner still holds this instance. Keep it running and check server status.")
                }
                let previous = try MacServerFiles.exists(plist) ? validateRegistration(plist, role: role) : nil
                if !MacServerFiles.samePath(loaded.program.path, manager.path) || (role == .foreground && previous?[7] == Role.frontend.rawValue) {
                    if role == .owner {
                        try withColdSocketReservations { try launch(["bootout", target(role)]) }
                    } else {
                        try launch(["bootout", target(role)])
                    }
                    registered = nil
                }
            }
            try applyRegistration(plist, arguments: arguments, role: role, persist: persist,
                                  isRegistered: registered != nil, isRunning: active != nil,
                                  loadedSpawnType: registered?.spawnType)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let serving = try peers()
            if let pid = serving.frontend, try MacServerFiles.samePath(processPath(pid), executable.path),
               startup == .manual || serving.owner != nil {
                // A cold trial must end with the candidate's own owner. An owner restarted from the
                // previous receipt would let the new frontend look ready while old code serves.
                if !requireCandidateOwner || startup == .manual { return }
                if let owner = serving.owner, try MacServerFiles.samePath(processPath(owner), executable.path) { return }
            }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw MacServerError("The server did not report ready. Check its launchd status, then repair the payload, permissions or startup setting.")
    }

    /// launchd prints `spawn type = interactive (4)` for a job loaded with `ProcessType=Interactive`
    /// and `daemon (3)` for one loaded without it. A job that prints nothing, or a format this does
    /// not know, is left alone rather than reloaded on a guess.
    static func isStale(spawnType: String?) -> Bool {
        guard let spawnType else { return false }
        return !spawnType.hasPrefix("interactive")
    }

    /// Points future starts at the selected payload, and reloads the job when what launchd has
    /// loaded would otherwise keep starting the old definition.
    func applyRegistration(_ plist: URL, arguments: [String], role: Role, persist: Bool,
                           isRegistered: Bool, isRunning: Bool, loadedSpawnType: String? = nil) throws {
        // The owner is never reloaded here: its current process continues to own all PTYs.
        let definitionChanged = try writeRegistration(plist, arguments: arguments, role: role, persist: persist)
        if !isRegistered {
            try bootstrap(plist, role: role, afterBootout: false)
        } else if role == .frontend || role == .foreground,
                  definitionChanged || Self.isStale(spawnType: loadedSpawnType) {
            // launchd keeps the definition it loaded, so a kickstart would start the frontend
            // from the old one. A job loaded as a background daemon is stale even when the file on
            // disk already says Interactive, because an earlier start rewrote the file without
            // reloading. Only the frontend is reloaded: the session owner is replaced by an
            // explicit restart request instead.
            try launch(["bootout", target(role)])
            try bootstrap(plist, role: role, afterBootout: true)
        } else if !isRunning {
            try launch(["kickstart", target(role)])
        }
    }

    /// Bootstraps a job, waiting out launchd's teardown of the one it replaces. Failing here would
    /// leave the job unloaded, so only a bounded wait is tolerated before the error is raised.
    private func bootstrap(_ plist: URL, role: Role, afterBootout: Bool) throws {
        let loader = LaunchdJobLoader(run: { [launchctl] arguments in
            do {
                let data = try launchctl(arguments)
                return .init(status: 0, output: String(decoding: data, as: UTF8.self))
            } catch {
                // The error only carries launchctl's text, so the status it reported is read back
                // from "Bootstrap failed: 37: …". The loader also knows the texts, but the status
                // keeps this exact where launchd words them differently.
                let text = error.localizedDescription
                let status = text.range(of: #"failed: (\d+)"#, options: .regularExpression)
                    .flatMap { Int32(text[$0].dropFirst("failed: ".count)) } ?? 1
                return .init(status: status, output: text)
            }
        }, sleep: launchdSleep)
        do {
            try loader.bootstrap(domain: domain(for: role), plist: plist.path, target: target(role), afterBootout: afterBootout)
        } catch {
            throw MacServerError("launchd could not bootstrap this server. Check macOS background items and service permissions. \(error.localizedDescription)")
        }
    }

    func selectedManagedOwnerExecutable() throws -> URL {
        // This is the root-controlled generation projection for an unprivileged launchd
        // owner. The manager writes it before selecting the corresponding private receipt.
        let label = Role.owner.label(in: paths)
        for plist in [paths.plist(.unattended, label: label), paths.plist(.manual, label: label)] {
            guard try MacServerFiles.exists(plist) else { continue }
            let directory = plist.deletingLastPathComponent()
            try MacServerFiles.check(directory, owner: 0, type: S_IFDIR, forbidden: 0o022)
            try MacServerFiles.requireNoACL(directory)
            let arguments = try validateRegistration(plist, role: .owner)
            let manager = URL(fileURLWithPath: arguments[0])
            let server = URL(fileURLWithPath: arguments[2])
            try MacServerFiles.directory(paths.payloads, owner: 0, group: 0, mode: 0o755, create: false)
            try MacServerFiles.directory(MacServerProvenance.payloadDirectory(of: server), owner: 0, group: 0, mode: 0o755, create: false)
            try MacServerFiles.payload(manager, owner: 0, mode: 0o755)
            try MacServerFiles.payload(server, owner: 0, mode: 0o755)
            try verifyManager(manager)
            try MacServerProvenance.verifyExecutable(server, identifier: MacServerProvenance.serverIdentifier)
            guard try ApplicationUpdate.digest(manager) == arguments[9],
                  try ApplicationUpdate.digest(server) == arguments[6] else {
                throw MacServerError("The selected managed owner payload changed. Run repair --action payload.")
            }
            // This manager knows the bundle, so the owner and its shells run from it. The plist
            // carries only the standalone digest, so the bundle's digest comes from the root-owned
            // record the installer wrote beside it. A bundle without a matching record is refused.
            if let bundled = try MacServerProvenance.bundledCounterpart(of: server) {
                guard try MacServerFiles.exists(bundled) else {
                    throw MacServerError("The selected managed owner's server bundle is missing. Run repair --action payload.")
                }
                let expected = try MacServerProvenance.serverBundleDigest(
                    in: MacServerProvenance.payloadDirectory(of: bundled), owner: 0)
                try MacServerFiles.payload(bundled, owner: 0, mode: 0o755)
                try MacServerProvenance.verifyExecutable(bundled, identifier: MacServerProvenance.serverIdentifier)
                guard try ApplicationUpdate.digest(bundled) == expected else {
                    throw MacServerError("The selected managed owner bundle changed. Run repair --action payload.")
                }
                return bundled
            }
            return server
        }
        throw MacServerError("The managed owner’s startup definition is missing. Run repair --action startup.")
    }

    /// Returns whether the file's content differs from what was there before.
    @discardableResult
    private func writeRegistration(_ plist: URL, arguments: [String], role: Role, persist: Bool) throws -> Bool {
        if persist, !paths.managed {
            try MacServerFiles.directory(plist.deletingLastPathComponent(), owner: paths.owner.uid,
                                         group: paths.owner.gid, mode: 0o755)
        }
        if persist, paths.managed {
            try MacServerFiles.check(plist.deletingLastPathComponent(), owner: 0, type: S_IFDIR, forbidden: 0o022)
            try MacServerFiles.requireNoACL(plist.deletingLastPathComponent())
        }
        if try MacServerFiles.exists(plist) { try validateRegistration(plist, role: role) }
        if let job = paths.bundledJob, role != .updates {
            guard arguments.count == 2 else {
                throw MacServerError("The bundled server startup definition needs its program and socket.")
            }
            let data = try job.definition(executable: URL(fileURLWithPath: arguments[0]), socketPath: arguments[1],
                                          label: role.label(in: paths),
                                          association: MacServerPermissionIdentity.launchdAssociation(managed: false))
            let previous = try job.contents(of: plist)
            if plist.path == job.file.path {
                try job.write(data)
            } else {
                try MacServerFiles.write(data, to: plist, mode: 0o644)
            }
            return previous != data
        }
        var definition: [String: Any] = [
            "Label": role.label(in: paths),
            "ProgramArguments": arguments,
            "RunAtLoad": true,
        ]
        if role != .updates,
           let association = MacServerPermissionIdentity.launchdAssociation(managed: paths.managed) {
            definition["AssociatedBundleIdentifiers"] = association
        }
        // Saved panes must outlive a restart, so they go in the instance's own state, not the
        // runtime directory under /private/tmp.
        let restoreDirectory = paths.state.appendingPathComponent("restore", isDirectory: true)
        if role != .updates {
            // Every shell a pane runs descends from this job. Without a type launchd treats it as
            // a background daemon and caps it, and everything it starts, at Utility priority.
            definition["ProcessType"] = "Interactive"
        }
        if role == .updates {
            definition["RunAtLoad"] = false
            definition["StartInterval"] = 60 * 60
        } else {
            definition["KeepAlive"] = ["SuccessfulExit": false]
            definition["ThrottleInterval"] = 10
            definition["EnvironmentVariables"] = ["MYTERM_RESTORE_DIRECTORY": restoreDirectory.path]
        }
        if paths.managed { definition["UserName"] = paths.owner.name }
        let data = try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
        let previous = try MacServerFiles.exists(plist) ? try Data(contentsOf: plist) : nil
        try MacServerFiles.write(data, to: plist, mode: 0o644)
        return previous != data
    }

    func prepareFutureOwner(executable: URL, manifest: MacServerProvenance.Manifest,
                            startup: MacServerManager.Startup, enabled: Bool) throws {
        guard startup != .manual else { return }
        let role = Role.owner
        let manager = MacServerProvenance.manager(beside: executable)
        let plist = paths.plist(enabled ? startup : .manual, label: role.label(in: paths))
        let arguments = try [manager.path, "--service-entry"] + entryArguments(executable: executable, manifest: manifest, role: role)
        try writeRegistration(plist, arguments: arguments, role: role, persist: enabled)
    }

    func reconcileInactiveOwner(executable: URL, startup: MacServerManager.Startup, enabled: Bool) throws {
        guard startup != .manual, try besidePeers().isEmpty, try !slotIsHeld() else { return }
        let job = try registeredJob(.owner)
        let selectedManager = MacServerProvenance.manager(beside: executable)
        if let job, job.process != nil || MacServerFiles.samePath(job.program.path, selectedManager.path) { return }
        let plist = paths.plist(enabled ? startup : .manual, label: Role.owner.label(in: paths))
        if job == nil, try !registered(.frontend) { return }
        guard try MacServerFiles.exists(plist),
              let configured = try validateRegistration(plist, role: .owner).first,
              MacServerFiles.samePath(configured, selectedManager.path) else {
            throw MacServerError("The selected session owner startup definition is missing or outdated. Run repair --action startup.")
        }
        guard let job else {
            // An explicit stop removes both jobs. A still-registered frontend needs its owner.
            try launch(["bootstrap", domain(for: .owner), plist.path])
            return
        }
        // The lock closes the race with KeepAlive starting another owner while the old
        // registration is being removed. A carrying owner always retains this lock.
        var replaced = false
        try withColdSocketReservations {
            guard let current = try registeredJob(.owner), current.process == nil,
                  MacServerFiles.samePath(current.program.path, job.program.path) else { return }
            try launch(["bootout", target(.owner)])
            replaced = true
        }
        if replaced { try launch(["bootstrap", domain(for: .owner), plist.path]) }
    }

    func scheduleUpdatePolling(manager: URL, startup: MacServerManager.Startup, startMissing: Bool = true) throws {
        guard !paths.managed, paths.bundledNamespace == nil, startup != .unattended else { return }
        let role = Role.updates
        let plist = paths.plist(startup, label: role.label(in: paths))
        let loaded = try registeredJob(role)
        let existing = try MacServerFiles.exists(plist)
        guard startMissing || loaded != nil || existing else { return }
        let arguments = [manager.path, "--poll-personal-updates", paths.instance]
        try writeRegistration(plist, arguments: arguments, role: role, persist: startup == .login)
        if let job = loaded, job.process == nil, !MacServerFiles.samePath(job.program.path, manager.path) {
            try launch(["bootout", target(role)])
            try launch(["bootstrap", domain(for: role), plist.path])
        } else if startMissing, loaded == nil {
            try launch(["bootstrap", domain(for: role), plist.path])
        }
    }

    func stopUpdatePolling(startup: MacServerManager.Startup, remove: Bool) throws {
        let role = Role.updates
        let locations = Set([paths.plist(startup, label: role.label(in: paths)),
                             paths.plist(.manual, label: role.label(in: paths))])
        let existing = try locations.filter { try MacServerFiles.exists($0) }
        for plist in existing { try validateRegistration(plist, role: role) }
        if !existing.isEmpty, try registered(role) { try launch(["bootout", target(role)]) }
        if remove {
            for plist in existing { try MacServerFiles.removeIfPresent(plist) }
        }
    }

    func removeInactiveFrontend(startup: MacServerManager.Startup, enabled: Bool) throws {
        let role: Role = startup == .manual ? .foreground : .frontend
        if try registered(role) {
            guard !(try peers().running) else {
                throw MacServerError("This server started during update preparation. Retry the live update.")
            }
            try launch(["bootout", target(role)])
        }
        let plist = paths.plist(enabled ? startup : .manual, label: role.label(in: paths))
        if try MacServerFiles.exists(plist) {
            try validateRegistration(plist, role: role)
            try MacServerFiles.removeIfPresent(plist)
        }
    }

    func stop(startup: MacServerManager.Startup, confirmed: Bool, coldRepair: MacServerActivation.Record? = nil) throws {
        let before = try peers()
        func verifyTrialPeer(_ pid: pid_t) throws {
            guard let coldRepair else { return }
            let executable = URL(fileURLWithPath: try processPath(pid))
            guard coldRepair.previous.matches(executable) || coldRepair.candidate.matches(executable) else {
                throw MacServerError("A different server generation is running. Its startup jobs and sessions were kept.")
            }
        }
        for pid in [before.frontend, before.first].compactMap({ $0 }) + before.beside { try verifyTrialPeer(pid) }
        let loaded = try roles(startup).reversed().filter { role in
            guard let job = try registeredJob(role) else { return false }
            if let coldRepair {
                try validateRecoveryJob(job, role: role, previous: coldRepair.previous, candidate: coldRepair.candidate)
            }
            return true
        }
        guard confirmed || (loaded.isEmpty && !before.running) else {
            throw MacServerError("Stopping this server may end its active terminal sessions. Repeat with --confirm-stop to proceed.")
        }
        for role in loaded { try launch(["bootout", target(role)]) }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        // A frontend can be running in the foreground without a launchd registration.
        let slotReaders = Self.ownerSlots.map { slot in { try slotPeer(slot) } }
        for readPeer in [{ try peer(paths.publicSocket) }, ownerPeer] + slotReaders {
            guard let pid = try readPeer() else { continue }
            guard let started = try processStart(pid) else { continue }
            try verifyTrialPeer(pid)
            if try readPeer() == pid, try processStart(pid) == started,
               kill(pid, SIGTERM) != 0, errno != ESRCH {
                throw MacServerFiles.system("stop the selected server process")
            }
            // A confirmed shutdown can invalidate the running code while its socket
            // still exists. Wait for the already authenticated process incarnation.
            while try processStart(pid) == started, ProcessInfo.processInfo.systemUptime < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        guard !(try peers().running), !(try roles(startup).contains { try registered($0) }) else {
            throw MacServerError("This server did not finish shutting down. Its payload and state are still installed.")
        }
        while try hasRunningPayload(), ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !(try hasRunningPayload()) else {
            throw MacServerError("A server process is still using an installed payload. Retry after it stops.")
        }
    }

    private func hasRunningPayload() throws -> Bool {
        try runningPayloads().contains { isInstalledServer($0) || isLegacyBundledTool($0) }
    }

    private func runningPayloads() throws -> [URL] {
        let type = UInt32(PROC_UID_ONLY)
        let ownerUID = UInt32(paths.owner.uid)
        let capacity = proc_listpids(type, ownerUID, nil, 0)
        guard capacity > 0 else { throw MacServerFiles.system("list selected owner’s processes") }
        var pids = [pid_t](repeating: 0, count: Int(capacity) / MemoryLayout<pid_t>.size + 64)
        let byteCount = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(type, ownerUID, buffer.baseAddress, Int32(buffer.count))
        }
        guard byteCount >= 0, Int(byteCount) < pids.count * MemoryLayout<pid_t>.size else {
            throw MacServerError("The owner’s process list changed during shutdown. Retry before removing the payload.")
        }
        var result: [URL] = []
        for pid in pids.prefix(Int(byteCount) / MemoryLayout<pid_t>.size) where pid > 1 {
            let path: String
            do { path = try processPath(pid) }
            catch SessionHostError.system("identify the running server payload", let code) where code == ESRCH || code == ENOENT {
                continue
            }
            let url = URL(fileURLWithPath: path)
            if isInstalledServer(url)
                || isInstalledTool(url, leaf: MacServerProvenance.managerName) || isLegacyBundledTool(url) {
                result.append(url)
            }
        }
        return result
    }

    private func retireColdJobs(_ previous: MacServerActivation.Generation, _ candidate: MacServerActivation.Generation,
                                startup: MacServerManager.Startup) throws {
        let live = try activationPeers()
        guard live.frontend == nil, live.owner == nil else {
            throw MacServerError("A server generation may still own this instance. Keep it running and check the server status.")
        }
        try withColdSocketReservations {
            let inactive = try roles(startup).reversed().filter { role in
                guard let job = try registeredJob(role) else { return false }
                guard job.process == nil else {
                    throw MacServerError("A server startup job is still running. Check its status before retrying.")
                }
                try validateRecoveryJob(job, role: role, previous: previous, candidate: candidate)
                return true
            }
            for role in inactive { try launch(["bootout", target(role)]) }
            let payloads = try runningPayloads()
            guard !payloads.contains(where: { previous.matches($0) || candidate.matches($0) }) else {
                throw MacServerError("A server generation is still starting. Check the server status before retrying.")
            }
        }
    }

    private func validateRecoveryJob(_ job: RegisteredJob, role: Role, previous: MacServerActivation.Generation,
                                     candidate: MacServerActivation.Generation) throws {
        guard let arguments = job.arguments, registrationMatches(arguments, role: role),
              let program = arguments.first, MacServerFiles.samePath(program, job.program.path) else {
            throw MacServerError("An unrelated launchd job uses this instance’s registration. Check its status before retrying.")
        }
        let executable = paths.bundledNamespace != nil ? job.program : URL(fileURLWithPath: arguments[2])
        if previous.matches(executable) || candidate.matches(executable) { return }
        guard role == .owner else {
            throw MacServerError("An unrelated frontend registration uses this instance’s launchd label.")
        }
        let mode: mode_t = paths.managed ? 0o755 : 0o700
        try MacServerFiles.payload(job.program, owner: paths.managerUID, mode: mode)
        try verifyManager(job.program)
        guard try ApplicationUpdate.digest(job.program) == arguments[9] else {
            throw MacServerError("The historical session owner registration no longer matches its verified manager.")
        }
    }

    private func withColdSocketReservations(_ body: () throws -> Void) throws {
        try MacServerFiles.directory(paths.runtime, owner: paths.owner.uid, group: paths.owner.gid)
        let owner = try reserveSocket(ownerSocket)
        defer { close(owner) }
        guard !(try slotIsHeld()) else {
            throw MacServerError("The session owner still holds this instance. Keep it running and check server status.")
        }
        let frontend = try reserveSocket(paths.publicSocket)
        defer { close(frontend) }
        try body()
    }

    private func reserveSocket(_ socket: URL) throws -> Int32 {
        let path = socket.path + ".lock"
        var fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 {
            if paths.managed, fchown(fd, paths.owner.uid, paths.owner.gid) != 0 {
                let error = MacServerFiles.system("prepare the server ownership lock")
                close(fd)
                throw error
            }
        } else if errno == EEXIST {
            fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw MacServerFiles.system("open the server ownership lock") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == paths.owner.uid, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw MacServerError("The server ownership lock could not be reserved. Keep the session owner running and check server status.")
        }
        return fd
    }

    func requireInactivePayload() throws {
        guard !(try registered(.foreground)), !(try registered(.frontend)), !(try registered(.owner)), !(try hasRunningPayload()) else {
            throw MacServerError("The installed payload is still in use. Stop this instance before repairing the damaged copy.")
        }
    }

    func prunePayloads(retaining generations: [MacServerActivation.Generation], startup: MacServerManager.Startup) throws {
        let owner = paths.managerUID
        let mode: mode_t = paths.managed ? 0o755 : 0o700
        guard try MacServerFiles.exists(paths.payloads) else { return }
        try MacServerFiles.directory(paths.payloads, owner: owner, group: paths.managerGID, mode: mode, create: false)
        var references = generations.map(\.executable)
        let startupLocations: [MacServerManager.Startup] = startup == .manual ? [.manual] : [.manual, startup]
        for role in roles(startup) + (paths.managed || paths.bundledNamespace != nil ? [] : [.updates]) {
            let domains = Set([domain(for: role), paths.domain, paths.managed ? "system" : "user/\(paths.owner.uid)"])
            for domain in domains {
                if let job = try registeredJob(role, domain: domain) { references.append(job.program) }
            }
            for location in startupLocations {
                let plist = paths.plist(location, label: role.label(in: paths))
                if try MacServerFiles.exists(plist), let program = try validateRegistration(plist, role: role).first {
                    references.append(URL(fileURLWithPath: program))
                }
            }
        }
        references += try runningPayloads()
        if let process = Bundle.main.executableURL { references.append(process) }
        let retained = Set(references.compactMap { executable -> String? in
            let folder = MacServerProvenance.payloadDirectory(of: executable)
            guard MacServerFiles.samePath(folder.deletingLastPathComponent().path, paths.payloads.path) else { return nil }
            return folder.lastPathComponent
        })
        let files = FileManager.default
        let folders = try files.contentsOfDirectory(at: paths.payloads, includingPropertiesForKeys: nil)
        var removed = 0
        for folder in folders {
            guard removed < 16 else { break }
            let name = folder.lastPathComponent
            guard !retained.contains(name),
                  name.wholeMatch(of: /[0-9a-f]{64}/) != nil ||
                    (name.hasPrefix(".install-") && UUID(uuidString: String(name.dropFirst(".install-".count))) != nil)
            else { continue }
            do {
                _ = try MacServerFiles.check(folder, owner: owner, type: S_IFDIR, forbidden: 0o022)
                if paths.managed { try MacServerFiles.requireNoACL(folder) }
                try files.removeItem(at: folder)
                removed += 1
            } catch {
                MacServerProvenance.logCleanup("remove an obsolete server payload", path: folder, error: error)
            }
        }
    }

    func removeRegistration(startup: MacServerManager.Startup) throws {
        for role in roles(startup) {
            for url in Set([paths.plist(startup, label: role.label(in: paths)), paths.plist(.manual, label: role.label(in: paths))]) {
                guard try MacServerFiles.exists(url) else { continue }
                try validateRegistration(url, role: role)
                try MacServerFiles.removeIfPresent(url)
            }
        }
    }

    @discardableResult
    private func validateRegistration(_ url: URL, role: Role) throws -> [String] {
        let info = try MacServerFiles.check(url, owner: paths.managerUID, type: S_IFREG, forbidden: 0o022)
        if paths.managed { try MacServerFiles.requireNoACL(url) }
        guard info.st_size <= 16_384,
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              (plist["Label"] as? String) == role.label(in: paths),
              let arguments = plist["ProgramArguments"] as? [String],
              registrationMatches(arguments, role: role),
              (plist["UserName"] as? String) == (paths.managed ? paths.owner.name : nil) else {
            throw MacServerError("A different service definition uses this instance’s launchd label. Check the startup registration.")
        }
        return arguments
    }

    private func registrationMatches(_ arguments: [String], role: Role) -> Bool {
        guard let program = arguments.first, let url = jobProgram(program) else { return false }
        if role == .updates { return arguments.dropFirst() == ["--poll-personal-updates", paths.instance] }
        if paths.bundledNamespace != nil {
            return arguments.count == 2 && MacServerFiles.samePath(arguments[1], paths.publicSocket.path)
        }
        return arguments.count == 10 && arguments[1] == "--service-entry"
            && arguments[2].hasPrefix("/")
            && MacServerProvenance.isServer(URL(fileURLWithPath: arguments[2]), in: url.deletingLastPathComponent())
            && MacServerFiles.samePath(arguments[3], paths.publicSocket.path)
            && MacServerFiles.samePath(arguments[4], paths.state.path)
            && arguments[5] == String(paths.owner.uid)
            && arguments[6].wholeMatch(of: /[0-9a-f]{64}/) != nil
            && (arguments[7] == role.rawValue || role == .foreground && arguments[7] == Role.frontend.rawValue)
            && arguments[8] == (paths.managed ? "keychain" : "file")
            && arguments[9].wholeMatch(of: /[0-9a-f]{64}/) != nil
    }

    func isLegacyBundledTool(_ url: URL) -> Bool {
        guard let namespace = paths.bundledNamespace else { return false }
        let build = url.deletingLastPathComponent()
        return (url.lastPathComponent == LocalRustWorkspaceServerLocation.previousDesktopExecutableName
                || url.lastPathComponent == LocalRustWorkspaceServerLocation.executableName)
            && build.lastPathComponent.wholeMatch(of: /[0-9a-f]{40,64}/) != nil
            && MacServerFiles.samePath(build.deletingLastPathComponent().path, namespace.appendingPathComponent("rust-terminal-servers").path)
    }

    private func isInstalledTool(_ url: URL, leaf: String) -> Bool {
        let build = MacServerProvenance.payloadDirectory(of: url)
        return url.lastPathComponent == leaf
            && build.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil
            && MacServerFiles.samePath(build.deletingLastPathComponent().path, paths.payloads.path)
    }

    private func isInstalledServer(_ url: URL) -> Bool {
        LocalRustWorkspaceServerLocation.isServerExecutableName(url.lastPathComponent)
            && isInstalledTool(url, leaf: url.lastPathComponent)
    }

    private func jobProgram(_ path: String) -> URL? {
        let url = URL(fileURLWithPath: path)
        if paths.bundledNamespace == nil {
            return isInstalledTool(url, leaf: MacServerProvenance.managerName) ? url : nil
        }
        if isInstalledServer(url) || isLegacyBundledTool(url) { return url }
        return nil
    }

    private struct RegisteredJob {
        let program: URL
        let process: pid_t?
        let arguments: [String]?
        let spawnType: String?
    }

    private func registered(_ role: Role) throws -> Bool { try registeredJob(role) != nil }

    private func registeredJob(_ role: Role, domain: String? = nil) throws -> RegisteredJob? {
        do {
            let service = domain.map { "\($0)/\(role.label(in: paths))" } ?? target(role)
            let data = try launchctl(["print", service])
            let prefix = "program = "
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            let program = lines.first { $0.hasPrefix(prefix) }
            guard let program, let url = jobProgram(String(program.dropFirst(prefix.count))) else {
                throw MacServerError("A different service uses this instance’s launchd label. Check the startup registration.")
            }
            let pidPrefix = "pid = "
            let process = lines.first { $0.hasPrefix(pidPrefix) }.flatMap {
                pid_t($0.dropFirst(pidPrefix.count))
            }
            let arguments: [String]?
            if let start = lines.firstIndex(of: "arguments = {"), let end = lines[(start + 1)...].firstIndex(of: "}") {
                arguments = Array(lines[(start + 1)..<end])
            } else {
                arguments = nil
            }
            let spawnPrefix = "spawn type = "
            let spawnType = lines.first { $0.hasPrefix(spawnPrefix) }.map { String($0.dropFirst(spawnPrefix.count)) }
            return RegisteredJob(program: url, process: process, arguments: arguments, spawnType: spawnType)
        } catch {
            let reason = error.localizedDescription
            if reason.contains("Could not find service") || reason.contains("Could not find domain") { return nil }
            throw error
        }
    }

    private func launch(_ arguments: [String]) throws {
        do {
            _ = try launchctl(arguments)
        } catch {
            throw MacServerError("launchd could not \(arguments[0]) this server. Check macOS background items and service permissions. \(error.localizedDescription)")
        }
    }

    private func processPath(_ pid: pid_t) throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &bytes, UInt32(bytes.count)) > 0 else {
            throw SessionHostError.system("identify the running server payload", errno)
        }
        return String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private struct ProcessStart: Equatable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    private func processStart(_ pid: pid_t, requireOwner: Bool = true) throws -> ProcessStart? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            let code = errno
            if code == ESRCH || code == ENOENT { return nil }
            throw SessionHostError.system("read the server process identity", code)
        }
        guard !requireOwner || info.pbi_uid == paths.owner.uid else {
            throw MacServerError("The running process changed during shutdown. Check status and try again.")
        }
        return ProcessStart(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
