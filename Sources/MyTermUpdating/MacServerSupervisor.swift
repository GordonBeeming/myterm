import CryptoKit
import Darwin
import Foundation
import MyTermContinuity

struct MacServerSupervisor {
    struct Peers {
        var frontend: pid_t?
        var owner: pid_t?
        var running: Bool { frontend != nil || owner != nil }
    }

    let paths: MacServerManager.Paths
    let launchctl: ([String]) throws -> Data

    init(_ paths: MacServerManager.Paths, launchctl: @escaping ([String]) throws -> Data) {
        self.paths = paths
        self.launchctl = launchctl
    }

    static func systemLaunchctl(_ arguments: [String]) throws -> Data {
        try ApplicationUpdate.runOutput("/bin/launchctl", arguments, timeout: 5)
    }

    private var ownerSocket: URL {
        let hash = SHA256.hash(data: Data(paths.publicSocket.lastPathComponent.utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
        return paths.runtime.appendingPathComponent(".o." + hash)
    }

    func peers() throws -> Peers {
        guard try MacServerFiles.exists(paths.runtime) else { return .init() }
        try MacServerFiles.check(paths.runtime, owner: paths.owner.uid, type: S_IFDIR, forbidden: 0o077)
        return Peers(frontend: try peer(paths.publicSocket), owner: try peer(ownerSocket))
    }

    private func peer(_ url: URL) throws -> pid_t? {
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
        guard location.lastPathComponent == MacServerProvenance.serverName,
              location.deletingLastPathComponent().lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              location.deletingLastPathComponent().deletingLastPathComponent().path == paths.payloads.path else {
            throw MacServerError("A different server installation answered on this instance’s socket. Resolve the socket ownership before proceeding.")
        }
        return pid
    }

    enum Role: String {
        case foreground, frontend, owner

        func label(in paths: MacServerManager.Paths) -> String {
            self == .owner ? paths.label + ".session-owner" : paths.label
        }
    }

    func entryArguments(executable: URL, manifest: MacServerProvenance.Manifest, role: Role) -> [String] {
        [executable.path, paths.publicSocket.path, paths.state.path, String(paths.owner.uid),
         manifest.serverSHA256, role.rawValue, paths.managed ? "keychain" : "file", manifest.managerSHA256]
    }

    static func runEntry(_ arguments: [String]) throws {
        guard arguments.count == 8, let uid = uid_t(arguments[3]), uid != 0, uid == geteuid(),
              arguments[0].hasPrefix("/"), arguments[1].hasPrefix("/"), arguments[2].hasPrefix("/"),
              arguments[4].wholeMatch(of: /[0-9a-f]{64}/) != nil,
              let role = Role(rawValue: arguments[5]), ["file", "keychain"].contains(arguments[6]),
              arguments[7].wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw MacServerError("The service entry must run under the configured non-root server owner.")
        }
        let executable = URL(fileURLWithPath: arguments[0])
        let socket = URL(fileURLWithPath: arguments[1])
        let state = URL(fileURLWithPath: arguments[2])
        let fileKeysAllowed = arguments[6] == "file"
        let payloadOwner: uid_t = fileKeysAllowed ? uid : 0
        let payloadMode: mode_t = fileKeysAllowed ? 0o700 : 0o755
        try MacServerFiles.payload(executable, owner: payloadOwner, mode: payloadMode)
        guard let manager = Bundle.main.executableURL else {
            throw MacServerError("The installed server manager path could not be verified.")
        }
        try MacServerFiles.payload(manager, owner: payloadOwner, mode: payloadMode)
        guard try ApplicationUpdate.digest(manager) == arguments[7] else {
            throw MacServerError("The installed manager has changed. Run repair --action payload from the original release.")
        }
        try MacServerProvenance.verifyExecutable(executable, identifier: MacServerProvenance.serverIdentifier)
        guard try ApplicationUpdate.digest(executable) == arguments[4] else {
            throw MacServerError("The installed server payload has changed. Run repair --action payload.")
        }
        try MacServerFiles.check(state, owner: uid, type: S_IFDIR, forbidden: 0o077)
        try checkCredentials(in: state, server: executable, fileKeysAllowed: fileKeysAllowed)
        try MacServerFiles.directory(socket.deletingLastPathComponent(), owner: uid, group: getegid())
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

    static func requireSessionOwner(_ server: URL, managedOwner: uid_t?) throws {
        let output: Data
        do {
            if let managedOwner {
                output = try ApplicationUpdate.runOutput("/usr/bin/sudo", ["-n", "-u", "#\(managedOwner)", "--",
                                                                            server.path, "--service-capabilities"], timeout: 5)
            } else {
                output = try ApplicationUpdate.runOutput(server.path, ["--service-capabilities"], timeout: 5)
            }
        } catch {
            throw MacServerError("This release could not confirm session owner support. Install a verified release that supports supervised startup and retry.")
        }
        guard output == Data("session-owner-v1\n".utf8) else {
            throw MacServerError("This release does not support a supervised session owner. Use a compatible verified release for login or unattended startup.")
        }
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

    private func target(_ role: Role) -> String { "\(paths.domain)/\(role.label(in: paths))" }

    func start(executable: URL, manifest: MacServerProvenance.Manifest, startup: MacServerManager.Startup,
               persist: Bool, enable: Bool) throws {
        if let pid = try peers().frontend {
            guard try processPath(pid) == executable.path else {
                throw MacServerError("A different server generation is running. Use the staged updater to switch releases.")
            }
        }
        let manager = executable.deletingLastPathComponent().appendingPathComponent(MacServerProvenance.managerName)
        for role in roles(startup) {
            let running = try peers()
            // A manual foreground server, and an older supervised live owner, already own the socket.
            if !persist, role == .foreground, running.frontend != nil { continue }
            if enable { try launch(["enable", target(role)]) }
            let plist = paths.plist(persist ? startup : .manual, label: role.label(in: paths))
            let arguments = [manager.path, "--service-entry"] + entryArguments(executable: executable, manifest: manifest, role: role)
            if try registered(role) {
                if persist, !(try MacServerFiles.exists(plist)) {
                    try writeRegistration(plist, arguments: arguments, role: role, persist: persist)
                }
                if (role == .owner ? running.owner : running.frontend) == nil {
                    try launch(["kickstart", target(role)])
                }
            } else {
                try writeRegistration(plist, arguments: arguments, role: role, persist: persist)
                try launch(["bootstrap", paths.domain, plist.path])
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        repeat {
            let serving = try peers()
            if let pid = serving.frontend, try processPath(pid) == executable.path,
               startup == .manual || serving.owner != nil { return }
            Thread.sleep(forTimeInterval: 0.05)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw MacServerError("The server did not report ready. Check its launchd status, then repair the payload, permissions or startup setting.")
    }

    private func writeRegistration(_ plist: URL, arguments: [String], role: Role, persist: Bool) throws {
        if persist, !paths.managed {
            try MacServerFiles.directory(plist.deletingLastPathComponent(), owner: paths.owner.uid,
                                         group: paths.owner.gid, mode: 0o755)
        }
        if persist, paths.managed {
            try MacServerFiles.check(plist.deletingLastPathComponent(), owner: 0, type: S_IFDIR, forbidden: 0o022)
            try MacServerFiles.requireNoACL(plist.deletingLastPathComponent())
        }
        if try MacServerFiles.exists(plist) { try validateRegistration(plist, role: role) }
        var definition: [String: Any] = [
            "Label": role.label(in: paths),
            "ProgramArguments": arguments,
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
        ]
        if paths.managed { definition["UserName"] = paths.owner.name }
        let data = try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
        try MacServerFiles.write(data, to: plist, mode: 0o644)
    }

    func stop(startup: MacServerManager.Startup, confirmed: Bool) throws {
        let before = try peers()
        let loaded = try roles(startup).reversed().filter { try registered($0) }
        guard confirmed || (loaded.isEmpty && !before.running) else {
            throw MacServerError("Stopping this server may end its active terminal sessions. Repeat with --confirm-stop to proceed.")
        }
        for role in loaded { try launch(["bootout", target(role)]) }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        // A frontend can be running in the foreground without a launchd registration.
        for socket in [paths.publicSocket, ownerSocket] {
            guard let pid = try peer(socket) else { continue }
            guard let started = try processStart(pid) else { continue }
            if try peer(socket) == pid, try processStart(pid) == started,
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
        let prefix = paths.payloads.path + "/"
        for pid in pids.prefix(Int(byteCount) / MemoryLayout<pid_t>.size) where pid > 1 {
            let path: String
            do { path = try processPath(pid) }
            catch SessionHostError.system("identify the running server payload", let code) where code == ESRCH || code == ENOENT {
                continue
            }
            if path.hasPrefix(prefix), path.hasSuffix("/" + MacServerProvenance.serverName) { return true }
        }
        return false
    }

    func requireInactivePayload() throws {
        guard !(try registered(.frontend)), !(try registered(.owner)), !(try hasRunningPayload()) else {
            throw MacServerError("The installed payload is still in use. Stop this instance before repairing the damaged copy.")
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

    private func validateRegistration(_ url: URL, role: Role) throws {
        let info = try MacServerFiles.check(url, owner: paths.managerUID, type: S_IFREG, forbidden: 0o022)
        guard info.st_size <= 16_384,
              let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any],
              (plist["Label"] as? String) == role.label(in: paths),
              let arguments = plist["ProgramArguments"] as? [String], arguments.count == 10,
              let manager = jobManager(arguments[0]), arguments[1] == "--service-entry",
              arguments[2] == manager.deletingLastPathComponent().appendingPathComponent(MacServerProvenance.serverName).path,
              arguments[3] == paths.publicSocket.path, arguments[4] == paths.state.path,
              arguments[5] == String(paths.owner.uid), arguments[6] == manager.deletingLastPathComponent().lastPathComponent,
              arguments[7] == role.rawValue, arguments[8] == (paths.managed ? "keychain" : "file"),
              arguments[9].wholeMatch(of: /[0-9a-f]{64}/) != nil,
              (plist["UserName"] as? String) == (paths.managed ? paths.owner.name : nil) else {
            throw MacServerError("A different service definition uses this instance’s launchd label. Check the startup registration.")
        }
    }

    private func jobManager(_ path: String) -> URL? {
        let manager = URL(fileURLWithPath: path)
        let generation = manager.deletingLastPathComponent()
        guard manager.lastPathComponent == MacServerProvenance.managerName,
              generation.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              generation.deletingLastPathComponent().path == paths.payloads.path else { return nil }
        return manager
    }

    private func registered(_ role: Role) throws -> Bool {
        do {
            let data = try launchctl(["print", target(role)])
            let text = String(decoding: data, as: UTF8.self)
            let prefix = "program = "
            guard text.split(separator: "\n").contains(where: {
                let line = $0.trimmingCharacters(in: .whitespaces)
                return line.hasPrefix(prefix) && jobManager(String(line.dropFirst(prefix.count))) != nil
            }) else {
                throw MacServerError("A different service uses this instance’s launchd label. Check the startup registration.")
            }
            return true
        } catch {
            let reason = error.localizedDescription
            if reason.contains("Could not find service") || reason.contains("Could not find domain") { return false }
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

    private func processStart(_ pid: pid_t) throws -> ProcessStart? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            let code = errno
            if code == ESRCH || code == ENOENT { return nil }
            throw SessionHostError.system("read the server process identity", code)
        }
        guard info.pbi_uid == paths.owner.uid else {
            throw MacServerError("The running process changed during shutdown. Check status and try again.")
        }
        return ProcessStart(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}
