import CryptoKit
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import OSLog

public struct MacServerManager {
    enum Startup: String, Codable {
        case manual, login, unattended
    }

    struct Context {
        var personalRoot: URL?
        var personalLaunchAgents: URL?
        var managedRoot = URL(fileURLWithPath: "/Library/Application Support/MyTerm Server")
        var runtimeRoot: URL?
        var bundledApp: URL?
        var activationRuntime: MacServerActivation.Runtime?
        var checkActivationCredentials = true
        var launchctl: ([String]) throws -> Data = MacServerSupervisor.systemLaunchctl
        var runServer: (URL, [String], [String: String], ((String) -> Void)?) throws -> Int32 = MacServerCommand.run
        var tell: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        var invokedAs = CommandLine.arguments.first ?? MacServerProvenance.managerName
    }

    /// Per-instance descriptor read by native callers and the staged updater.
    public struct Status: Codable {
        public let instance: String
        public let instanceID: UUID
        public let ownerUID: uid_t
        public let startup: String
        public let enabled: Bool
        public let installed: Bool
        public let running: Bool
        public let frontendPID: pid_t?
        public let sessionOwnerPID: pid_t?
        public let stateDirectory: URL
        public let socketPath: String
        public let executable: URL
        public let manager: URL
        public let version: String
        public let build: String
        public let channel: UpdateCheck.Channel
        public let payloadSHA256: String
        public let automaticActivation: Bool
        public let pinnedVersion: String?
        public let activationStatus: String?
        public let failedAutomaticUpdateVersion: String?
        /// Every running session owner. `version` above is the selected release, which an owner
        /// started before the last update is not on.
        public let owners: [MacServerOwnerReport.Owner]?
        /// Terminals still held by an earlier release; nil when that can't be told.
        public let sessionsOnEarlierVersions: Int?
    }

    private struct Installation: Codable {
        var schema = 1
        let instanceID: UUID
        let ownerUID: uid_t
        let startup: Startup
        let automaticActivation: Bool
        let pinnedVersion: String?
        var manifest: MacServerProvenance.Manifest
        var enabled: Bool
        var installed: Bool
        var erased: Bool?
        var startupPending: Bool?
        var removalPending: Bool?
        var erasePending: Bool?
        var usesGenerationDirectory: Bool?
    }

    struct Owner {
        let uid: uid_t
        let gid: gid_t
        let name: String
        let home: URL

        init(name requested: String?) throws {
            guard let entry = requested.map({ getpwnam($0) }) ?? getpwuid(geteuid()),
                  entry.pointee.pw_uid != 0, let name = entry.pointee.pw_name,
                  let home = entry.pointee.pw_dir else {
                throw MacServerError("Choose an existing non-root macOS account for this server.")
            }
            uid = entry.pointee.pw_uid
            gid = entry.pointee.pw_gid
            self.name = String(cString: name)
#if MYTERM_TEST_SERVER_MANAGER
            self.home = MacServerTestHook.home
#else
            self.home = URL(fileURLWithPath: String(cString: home)).resolvingSymlinksInPath()
#endif
        }
    }

    struct Paths {
        let instance: String
        let owner: Owner
        let managed: Bool
        let root: URL
        let runtime: URL
        let label: String
        var bundledNamespace: URL?
        var personalLaunchAgents: URL?
        var bundledJob: LocalRustServerJob? {
            bundledNamespace.map { namespace in
                LocalRustServerJob(location: .init(namespace: namespace, appIdentifier: MacServerProvenance.appIdentifier),
                                   home: owner.home)
            }
        }
        var state: URL { root.appendingPathComponent("state") }
        var activationJournal: URL { root.appendingPathComponent("activation.json") }
        var config: URL { root.appendingPathComponent("installation.json") }
        var payloads: URL { root.appendingPathComponent("payloads") }
        var publicSocket: URL { runtime.appendingPathComponent("terminal.sock") }
        var domain: String { managed ? "system" : "gui/\(owner.uid)" }
        var managerUID: uid_t { managed ? 0 : owner.uid }
        var managerGID: gid_t { managed ? 0 : owner.gid }

        func payload(_ manifest: MacServerProvenance.Manifest, generationLayout: Bool) -> URL {
            payloads.appendingPathComponent(generationLayout ? manifest.directoryName : manifest.serverSHA256)
        }

        func server(_ manifest: MacServerProvenance.Manifest, generationLayout: Bool) throws -> URL {
            try MacServerProvenance.installedServer(in: payload(manifest, generationLayout: generationLayout), manifest: manifest)
        }

        func plist(_ startup: Startup, label: String) -> URL {
            if let bundledJob {
                return bundledJob.startsAtLogin ? bundledJob.loginFile : runtime.appendingPathComponent("service.plist")
            }
            return switch startup {
            case .manual: root.appendingPathComponent("\(label).plist")
            case .login: (personalLaunchAgents ?? owner.home.appendingPathComponent("Library/LaunchAgents")).appendingPathComponent("\(label).plist")
            case .unattended: URL(fileURLWithPath: "/Library/LaunchDaemons/\(label).plist")
            }
        }
    }

    private let context: Context
    private let verifySource: (URL) throws -> MacServerProvenance.Manifest
    private let verifyInstalled: (URL, MacServerProvenance.Manifest) throws -> Void
    private let verifyManager: (URL) throws -> Void

    public init() {
#if MYTERM_TEST_SERVER_MANAGER
        self.init(context: .init(), verifySource: MacServerTestHook.verifyApp,
                  verifyInstalled: MacServerTestHook.verify, verifyManager: MacServerTestHook.verifyExecutable)
#else
        self.init(context: .init(), verifySource: MacServerProvenance.verifyDistributionApp,
                  verifyInstalled: MacServerProvenance.verifyInstalledServer,
                  verifyManager: { try MacServerProvenance.verifyExecutable($0, identifier: MacServerProvenance.managerIdentifier) })
#endif
    }

    /// launchd can retain the manager from a live handoff. On its next owner start,
    /// resolve the private installation receipt again before executing verified bytes.
    static func selectedLoginOwnerStartup(state: URL, registered: URL, uid: uid_t) throws -> MacServerActivation.Generation? {
        let root = state.deletingLastPathComponent()
        let payloads = root.appendingPathComponent("payloads")
        let payload = MacServerProvenance.payloadDirectory(of: registered)
        guard state.lastPathComponent == "state", MacServerProvenance.isServer(registered, in: payload),
              payload.lastPathComponent.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              MacServerFiles.samePath(payload.deletingLastPathComponent().path, payloads.path) else {
            throw MacServerError("The session owner registration points outside the installed instance.")
        }
        let receipt = root.appendingPathComponent("installation.json")
        let info = try MacServerFiles.check(receipt, owner: uid, type: S_IFREG, forbidden: 0o077)
        guard info.st_size <= 8192,
              let saved = try? JSONDecoder().decode(Installation.self, from: Data(contentsOf: receipt)),
              saved.schema == 1, saved.ownerUID == uid, saved.installed, saved.erased != true,
              saved.startup == .login else {
            throw MacServerError("The session owner cannot read the selected installation. Run repair --action startup.")
        }
        let journal = try MacServerActivation.read(file: root.appendingPathComponent("activation.json"), uid: uid)
        if let journal, journal.phase == .coldStarting,
           journal.previous.matches(registered) || journal.candidate.matches(registered) {
            // An in-progress cold trial or rollback supplies its own verified launch arguments.
            return nil
        }
        let manifest = saved.manifest
        let name = saved.usesGenerationDirectory == true ? manifest.directoryName : manifest.serverSHA256
        guard name.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw MacServerError("The selected session owner payload identifier is invalid.")
        }
        let folder = payloads.appendingPathComponent(name)
        let server = try MacServerProvenance.installedServer(in: folder, manifest: manifest)
        let manager = folder.appendingPathComponent(MacServerProvenance.managerName)
        try MacServerFiles.directory(payloads, owner: uid, group: getegid(), create: false)
        try MacServerFiles.directory(folder, owner: uid, group: getegid(), create: false)
        try MacServerFiles.payload(server, owner: uid, mode: 0o700)
        try MacServerFiles.payload(manager, owner: uid, mode: 0o700)
#if MYTERM_TEST_SERVER_MANAGER
        try MacServerTestHook.verify(server, manifest: manifest)
        try MacServerTestHook.verify(manager, manifest: manifest)
#else
        try MacServerProvenance.verifyInstalledServer(server, manifest: manifest)
        try MacServerProvenance.verifyInstalledManager(manager, manifest: manifest)
#endif
        return .init(executable: server, manifest: manifest)
    }

    static func managedOwnerPaths(state: URL, socket: URL, uid: uid_t) throws -> Paths {
        let manager = MacServerManager()
        let owner = try Owner(name: nil)
        let root = state.deletingLastPathComponent()
        let instance = root.lastPathComponent
        let base = manager.context.managedRoot.appendingPathComponent(String(uid))
        guard owner.uid == uid, Options.isInstanceName(instance), state.lastPathComponent == "state",
              MacServerFiles.samePath(root.deletingLastPathComponent().path, base.path) else {
            throw MacServerError("The managed session owner registration points outside its installed instance.")
        }
        let hash = instanceHash(root)
        let paths = Paths(instance: instance, owner: owner, managed: true, root: root,
                          runtime: base.appendingPathComponent(".r" + hash.prefix(20)),
                          label: MacServerProvenance.appIdentifier + ".local-terminal." + hash)
        guard MacServerFiles.samePath(socket.path, paths.publicSocket.path) else {
            throw MacServerError("The managed session owner registration contains a different socket.")
        }
        try manager.prepareRoot(paths, create: false)
        return paths
    }

    private static func instanceHash(_ root: URL) -> String {
        SHA256.hash(data: Data(root.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Called by the installed personal update job. A successful poll can stage and activate
    /// a release without the desktop application or a terminal process getting involved.
    public static func pollForPersonalUpdate(instance: String) async throws -> Data? {
        let current = try MacServerManager().personalStatus(for: instance)
        guard current.automaticActivation, current.pinnedVersion == nil, current.installed,
              current.frontendPID != nil, current.sessionOwnerPID != nil else { return nil }
        if let invoked = Bundle.main.executableURL, invoked.lastPathComponent == MacServerProvenance.managerName,
           !MacServerFiles.samePath(invoked.path, current.manager.path) {
            // An already loaded timer may keep its old Program after the receipt
            // changes. The next invocation runs the selected signed manager in place.
            let manager = MacServerManager()
            let config = try manager.paths(for: Options(["status", "--instance", instance]))
            guard let saved = try manager.load(config), saved.instanceID == current.instanceID,
                  MacServerFiles.samePath(config.payload(saved.manifest, generationLayout: saved.usesGenerationDirectory == true)
                    .appendingPathComponent(MacServerProvenance.managerName).path, current.manager.path) else {
                throw MacServerError("The selected update poller changed. The next scheduled check will retry.")
            }
            try MacServerFiles.payload(current.manager, owner: config.owner.uid, mode: 0o700)
            try MacServerProvenance.verifyInstalledManager(current.manager, manifest: saved.manifest)
            try current.manager.path.withCString { program in
                try "--poll-personal-updates".withCString { poll in
                    try instance.withCString { name in
                        var argv = [UnsafeMutablePointer(mutating: program), UnsafeMutablePointer(mutating: poll),
                                    UnsafeMutablePointer(mutating: name), nil]
                        _ = execv(program, &argv)
                        throw MacServerFiles.system("run the selected automatic update poller")
                    }
                }
            }
        }
        var request = URLRequest(url: current.channel.endpoint)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw MacServerError("The server update feed was unavailable. The next scheduled check will retry.")
        }
        guard let release = try UpdateCheck.availability(currentVersion: current.version, latestReleaseJSON: data,
            channel: current.channel, installedChannel: current.channel).release, release.asset != nil,
              current.failedAutomaticUpdateVersion.flatMap(AppVersion.init) != release.version else { return nil }
        return try await MacServerProvenance.withVerifiedReleaseApp(release) { app in
            try MacServerManager().execute(["update", "--instance", instance, "--automatic", "--source-app", app.path])
        }
    }

    public func personalStatus(for instance: String) throws -> Status {
        guard let result = try execute(["status", "--instance", instance]) else {
            throw MacServerError("The server manager did not return this instance’s status.")
        }
        return try JSONDecoder().decode(Status.self, from: result)
    }

    init(context: Context,
         verifySource: @escaping (URL) throws -> MacServerProvenance.Manifest,
         verifyInstalled: @escaping (URL, MacServerProvenance.Manifest) throws -> Void,
         verifyManager: @escaping (URL) throws -> Void = { _ in }) {
        self.context = context
        self.verifySource = verifySource
        self.verifyInstalled = verifyInstalled
        self.verifyManager = verifyManager
    }

    public func execute(_ arguments: [String]) throws -> Data? {
        if arguments == ["--help"] || arguments == ["help"] { return Data(Options.usage.utf8) }
        if arguments.first == "update-bundled" || arguments.first == "sync-bundled" {
            return try updateBundled(Array(arguments.dropFirst()), packageManager: arguments.first == "sync-bundled")
        }
        if arguments.first == "--service-entry" {
            try MacServerSupervisor.runEntry(Array(arguments.dropFirst()))
            return nil
        }
        if arguments.first == "account" || arguments.first == "agent-hooks" {
            try serverCommand(MacServerCommand(arguments))
            return nil
        }
        let options = try Options(arguments)
        let paths = try paths(for: options)
        let creates = options.command == "install"
        try prepareRoot(paths, create: creates)
        let lock = try MacServerFiles.lock(paths.root.appendingPathComponent("manager.lock"), owner: paths.managerUID)
        defer { MacServerFiles.unlock(lock) }
        let previous = try load(paths)
        var installation: Installation
        var startupIssue: String?
        if creates {
            installation = try install(options, paths: paths, previous: previous)
        } else {
            guard let previous else {
                throw MacServerError("This MyTerm server instance is missing. Run install with a verified release.")
            }
            installation = previous
            let activation = activation(for: installation, paths: paths)
            var stopRecovery: MacServerActivation.Record?
            if installation.installed, let record = try activation.recover() {
                installation = try load(paths) ?? installation
                if record.phase == .repair, !["status", "update"].contains(options.command) {
                    guard options.command == "stop", options.flags.contains("--confirm-stop") else {
                        throw MacServerError(record.message)
                    }
                    if record.owner != nil, try !activation.canStopForRepair(record) {
                        throw MacServerError(record.message)
                    }
                    stopRecovery = record
                }
                if options.command == "status", [.activated, .restored].contains(record.phase) {
                    startupIssue = reconcileRestartGeneration(installation, paths: paths)
                }
            }
            if options.command == "update" {
                installation = try update(options, paths: paths, installation: installation)
            } else {
                let coldRepair = stopRecovery.flatMap { $0.owner == nil ? $0 : nil }
                try operate(options, paths: paths, installation: &installation, coldRepair: coldRepair)
                if stopRecovery != nil { try activation.recover() }
            }
        }
        let peers = installation.installed ? try supervisor(paths).peers() : .init()
        let payload = paths.payload(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
        let history = try activation(for: installation, paths: paths).read()
        let report = try supervisor(paths).ownerReport(
            peers, restoreDirectory: paths.state.appendingPathComponent("restore", isDirectory: true),
            selectedVersion: installation.manifest.version)
        let status = Status(instance: paths.instance, instanceID: installation.instanceID, ownerUID: paths.owner.uid,
                            startup: installation.startup.rawValue, enabled: installation.enabled,
                            installed: installation.installed, running: peers.running, frontendPID: peers.frontend,
                            sessionOwnerPID: peers.owner, stateDirectory: paths.state,
                            socketPath: paths.publicSocket.path,
                            executable: try MacServerProvenance.installedServer(in: payload, manifest: installation.manifest),
                            manager: payload.appendingPathComponent(MacServerProvenance.managerName),
                            version: installation.manifest.version, build: installation.manifest.build,
                            channel: installation.manifest.channel, payloadSHA256: installation.manifest.serverSHA256,
                            automaticActivation: installation.automaticActivation,
                            pinnedVersion: installation.pinnedVersion,
                            activationStatus: startupIssue ?? history?.message,
                            failedAutomaticUpdateVersion: history?.failedCandidate?.version,
                            owners: report.owners,
                            sessionsOnEarlierVersions: report.sessionsOnEarlierVersions)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(status)
    }

    private func serverCommand(_ command: MacServerCommand) throws {
        let target = try commandTarget(command.instance)
        let channel = target.installation.manifest.channel
        let arguments = MacServerCommand.serverArguments(command, state: target.paths.state, channel: channel)
        let relay = command.relay ?? MacServerCommand.defaultRelay(channel)
        if command.kind == .approve, isatty(STDIN_FILENO) == 1 {
            context.tell("Type the 8-digit code shown on the new device, then press Return.")
        }
        var ready = false
        let watched = command.kind == .create || command.kind == .join
        let line: ((String) -> Void)? = watched ? { text in
            guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
            if value["state"] as? String == "ready" { ready = true }
            if command.kind == .join, let request = value["requestID"] as? String, let code = value["code"] as? String {
                context.tell("On the first server run: MyTermServerManager account approve \(request) --instance NAME, then type \(code).")
            }
        } : nil
        // The service runs with its owner's home, so agent settings are looked for there too.
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = target.paths.owner.home.path
        let status = try context.runServer(target.server, arguments, environment, line)
        guard status == 0 else {
            throw MacServerError("The server command did not finish (exit \(status)). Its message is above. It is safe to run again.")
        }
        guard ready else { return }
        let running = try supervisor(target.paths).peers().frontend != nil
        context.tell(MacServerCommand.nextStep(command, relay: relay, manager: context.invokedAs,
                                               running: running, startup: target.installation.startup.rawValue))
    }

    /// The verified server of an installed personal instance. The instance lock is not held while
    /// the command runs: a sign-in can take minutes, and updates and status must not wait for it.
    private func commandTarget(_ instance: String) throws -> (paths: Paths, installation: Installation, server: URL) {
        let uid = geteuid()
        let paths = try paths(for: Options(["status", "--instance", instance]))
        if !(try MacServerFiles.exists(paths.config)),
           try MacServerFiles.exists(context.managedRoot.appendingPathComponent(String(uid))
                .appendingPathComponent(instance).appendingPathComponent("installation.json")) {
            throw MacServerCommand.managedRefusal
        }
        try prepareRoot(paths, create: false)
        let lock = try MacServerFiles.lock(paths.root.appendingPathComponent("manager.lock"), owner: paths.managerUID)
        defer { MacServerFiles.unlock(lock) }
        guard let installation = try load(paths), installation.installed else {
            throw MacServerError("This MyTerm server instance is not installed. Run install with a verified release.")
        }
        let server = try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
        try checkPayload(server, paths: paths)
        try verifyInstalled(server, installation.manifest)
        try MacServerFiles.directory(paths.state, owner: paths.owner.uid, group: paths.owner.gid, create: false)
        return (paths, installation, server)
    }

    private func updateBundled(_ arguments: [String], packageManager: Bool) throws -> Data {
        let usage = "Usage: MyTermServerManager update-bundled --namespace /path/to/workspaces --current-app /path/myterm.app --source-app /path/myterm.app [--channel stable|beta] [--confirm-switch-back]"
        var iterator = arguments.makeIterator()
        var values: [String: String] = [:]
        var confirmsSwitchBack = false
        while let key = iterator.next() {
            if key == "--confirm-switch-back", !packageManager, !confirmsSwitchBack {
                confirmsSwitchBack = true
                continue
            }
            guard ["--namespace", "--current-app", "--source-app", "--channel"].contains(key),
                  values[key] == nil, let value = iterator.next() else { throw MacServerError(usage) }
            values[key] = value
        }
        guard let namespace = values["--namespace"], namespace.hasPrefix("/"),
              let sourceApp = values["--source-app"], sourceApp.hasPrefix("/") else { throw MacServerError(usage) }
        let current: MacServerProvenance.Manifest?
        if packageManager {
            current = nil
        } else {
            guard let currentPath = values["--current-app"], currentPath.hasPrefix("/") else { throw MacServerError(usage) }
            current = try verifySource(URL(fileURLWithPath: currentPath))
        }
        let channel = values["--channel"].flatMap(UpdateCheck.Channel.init)
        guard channel != nil || values["--channel"] == nil else { throw MacServerError(usage) }
        let profile = URL(fileURLWithPath: namespace)
        if packageManager, !(try MacServerFiles.exists(profile)) { return Data() }
        try checkBundledSwitchBack(profile: profile, source: URL(fileURLWithPath: sourceApp), current: current,
                                   confirmed: confirmsSwitchBack, packageManager: packageManager)
        let message = try BundledMacServer(namespace: profile).update(
            from: URL(fileURLWithPath: sourceApp), current: current,
            channel: packageManager ? .stable : (channel ?? current?.channel ?? .stable), automatic: packageManager)
        return Data(message.utf8)
    }

    /// The app's own server is not switched to an older release over terminals or conversations
    /// that release could not see. A person may accept hidden conversations; a package manager
    /// has nobody to ask.
    private func checkBundledSwitchBack(profile: URL, source: URL, current: MacServerProvenance.Manifest?,
                                        confirmed: Bool, packageManager: Bool) throws {
        // Only the version is read here; the update verifies the app before any of it runs.
        let target = try MacServerProvenance.readManifest(source).version
        let currentVersion = current?.version ?? target
        switch ServerSwitchBack.verdict(
            currentVersion: currentVersion, targetVersion: target, target: source,
            restoreDirectory: profile.appendingPathComponent("restore-state", isDirectory: true)) {
        case .goAhead: return
        case .wait(let reason): throw MacServerError(reason)
        case .confirm(_, let message):
            if confirmed { return }
            throw MacServerError(packageManager
                ? message + " Open MyTerm to switch back."
                : message + " Repeat with --confirm-switch-back to switch back.")
        }
    }

    private func paths(for options: Options) throws -> Paths {
        let managed = options.values["--owner"] != nil
        guard managed == (geteuid() == 0) else {
            throw MacServerError(managed
                ? "Administrator approval is required for a managed unattended server. Run the command as an administrator with --owner."
                : "Run personal commands as the server owner. A managed command requires --owner.")
        }
        let owner = try Owner(name: options.values["--owner"])
        let base = managed ? context.managedRoot.appendingPathComponent(String(owner.uid))
            : (context.personalRoot ?? owner.home.appendingPathComponent("Library/Application Support/MyTerm Server"))
        let root = base.appendingPathComponent(options.instance)
        let hash = Self.instanceHash(root)
        let runtime: URL
        if managed {
            runtime = base.appendingPathComponent(".r" + hash.prefix(20))
        } else {
            let temporary = try context.runtimeRoot ?? Self.ownerTemporaryDirectory(owner.uid)
            runtime = temporary.appendingPathComponent(".m" + hash.prefix(20))
        }
        return Paths(instance: options.instance, owner: owner, managed: managed, root: root,
                     runtime: runtime,
                     label: MacServerProvenance.appIdentifier + ".local-terminal." + hash,
                     personalLaunchAgents: context.personalLaunchAgents)
    }

    private static func ownerTemporaryDirectory(_ owner: uid_t) throws -> URL {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard (2...4096).contains(length) else { throw MacServerFiles.system("locate the owner’s temporary directory") }
        var bytes = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &bytes, length) == length else {
            throw MacServerFiles.system("read the owner’s temporary directory")
        }
        let name = String(decoding: bytes.prefix(length - 1).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let dir = URL(fileURLWithPath: name).resolvingSymlinksInPath()
        try MacServerFiles.check(dir, owner: owner, type: S_IFDIR, forbidden: 0o077)
        return dir
    }

    private func prepareRoot(_ paths: Paths, create: Bool) throws {
        let base = paths.root.deletingLastPathComponent()
        if !create, !(try MacServerFiles.exists(paths.root)) {
            throw MacServerError("This MyTerm server instance is missing. Run install with a verified release.")
        }
        if paths.managed {
            let support = context.managedRoot.deletingLastPathComponent()
            try MacServerFiles.check(support.deletingLastPathComponent(), owner: 0, type: S_IFDIR, forbidden: 0o022)
            try MacServerFiles.requireNoACL(support.deletingLastPathComponent())
            try MacServerFiles.check(support, owner: 0, type: S_IFDIR, forbidden: 0o022)
            try MacServerFiles.requireNoACL(support)
            try MacServerFiles.directory(context.managedRoot, owner: 0, group: 0, mode: 0o755, create: create)
        } else if create {
            try FileManager.default.createDirectory(at: base.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try MacServerFiles.directory(base, owner: paths.managerUID, group: paths.managerGID,
                                     mode: paths.managed ? 0o711 : 0o700, create: create)
        try MacServerFiles.directory(paths.root, owner: paths.managerUID, group: paths.managerGID,
                                     mode: paths.managed ? 0o711 : 0o700, create: create)
    }

    private func load(_ paths: Paths) throws -> Installation? {
        guard try MacServerFiles.exists(paths.config) else { return nil }
        try MacServerFiles.check(paths.config, owner: paths.managerUID, type: S_IFREG, forbidden: 0o077)
        let handle = try FileHandle(forReadingFrom: paths.config)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: 8193), data.count <= 8192,
              let installation = try? JSONDecoder().decode(Installation.self, from: data),
              installation.schema == 1, installation.ownerUID == paths.owner.uid,
              (installation.startup == .unattended) == paths.managed,
              AppVersion(installation.manifest.version) != nil,
              UInt64(installation.manifest.build) != nil,
              installation.manifest.serverSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              installation.manifest.managerSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw MacServerError("The installation record is invalid. Restore it from a trusted backup.")
        }
        return installation
    }

    private func save(_ install: Installation, paths: Paths) throws {
        try MacServerFiles.write(JSONEncoder().encode(install), to: paths.config, mode: 0o600)
    }

    private func supervisor(_ paths: Paths) -> MacServerSupervisor {
        MacServerSupervisor(paths, launchctl: context.launchctl, verifyManager: verifyManager)
    }

    private func install(_ options: Options, paths: Paths, previous: Installation?) throws -> Installation {
        guard previous?.removalPending != true else {
            throw MacServerError("An earlier removal is incomplete. Run uninstall again before reinstalling.")
        }
        let retained = previous?.erased == true ? nil : previous
        let startup: Startup
        if let value = options.values["--startup"] {
            guard let selected = Startup(rawValue: value) else {
                throw MacServerError("Choose --startup manual, login or unattended.")
            }
            startup = selected
        } else {
            startup = retained?.startup ?? (paths.managed ? .unattended : .manual)
        }
        guard (startup == .unattended) == paths.managed else {
            throw MacServerError("Unattended startup requires administrator approval and --owner. Manual and login startup run as your account.")
        }
        let resetsPolicy = options.flags.contains("--reset-update-policy")
        guard !resetsPolicy || (options.values["--pin"] == nil && !options.flags.contains("--no-auto-update")) else {
            throw MacServerError("Use --reset-update-policy without --pin or --no-auto-update.")
        }
        let savedPolicy = resetsPolicy ? nil : retained
        let pin = options.values["--pin"] ?? savedPolicy?.pinnedVersion
        if let pin, AppVersion(pin) == nil { throw MacServerError("Choose a version such as 1.2.3 for --pin.") }
        let automatic = pin == nil && !paths.managed && !options.flags.contains("--no-auto-update")
            && (savedPolicy?.automaticActivation ?? true)
        if let previous, previous.installed {
            guard previous.startup == startup, previous.automaticActivation == automatic,
                  previous.pinnedVersion == pin else {
                throw MacServerError("This instance already has a startup mode and update policy. Uninstall while retaining its state before changing them. Reinstall with --reset-update-policy to restore the default policy.")
            }
        }
        let manifest = try provision(paths, from: options.values["--source-app"],
                                     expected: previous?.installed == true ? previous?.manifest : nil,
                                     retained: retained?.manifest, pin: pin,
                                     generationLayout: previous?.installed == true && previous?.usesGenerationDirectory == true)
        try prepareOwnerDirectory(paths.state, paths: paths)
        if paths.managed { try prepareOwnerDirectory(paths.runtime, paths: paths) }
        var result = Installation(instanceID: previous?.erased == true ? UUID() : (previous?.instanceID ?? UUID()),
                                  ownerUID: paths.owner.uid,
                                  startup: startup, automaticActivation: automatic, pinnedVersion: pin,
                                  manifest: manifest, enabled: startup != .manual, installed: true)
        if let previous, previous.installed {
            result.enabled = previous.enabled
            result.usesGenerationDirectory = previous.usesGenerationDirectory
        }
        result.startupPending = result.enabled && (previous?.startupPending == true || previous?.installed != true)
        try save(result, paths: paths)
        if result.startupPending == true {
            try start(result, paths: paths, persist: true)
            result.startupPending = false
            try save(result, paths: paths)
        }
        return result
    }

    private func provision(_ paths: Paths, from source: String?, expected: MacServerProvenance.Manifest?,
                           retained: MacServerProvenance.Manifest? = nil, pin: String?,
                           repair: Bool = false, generationLayout: Bool = false,
                           policy: ((MacServerProvenance.Manifest, URL) throws -> Void)? = nil) throws -> MacServerProvenance.Manifest {
        let app = source.map { URL(fileURLWithPath: $0) } ?? context.bundledApp
            ?? Bundle.main.executableURL?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            ?? Bundle.main.bundleURL
        guard source?.hasPrefix("/") ?? true, app.pathExtension == "app" else {
            throw MacServerError("Supply the absolute path of the verified MyTerm app with --source-app.")
        }
        if paths.managed { try MacServerFiles.requireManagedSource(app) }
        let authorizeRepair: (() throws -> Void)? = repair ? { try supervisor(paths).requireInactivePayload() } : nil
        let payload = try MacServerProvenance.stage(
            from: app, into: paths.payloads, fileMode: paths.managed ? 0o755 : 0o700,
            verifyApp: { snapshot in
                let manifest = try verifySource(snapshot)
                try policy?(manifest, snapshot)
                if let expected, expected != manifest {
                    throw MacServerError("Use the staged updater to change releases, or supply the currently installed release for repair.")
                }
                if let retained {
                    guard let candidate = AppVersion(manifest.version), let previous = AppVersion(retained.version),
                          let candidateBuild = UInt64(manifest.build), let previousBuild = UInt64(retained.build),
                          candidate > previous || candidate == previous && candidateBuild >= previousBuild else {
                        throw MacServerError("An older release cannot be installed over retained state and enrollment keys.")
                    }
                    guard manifest.channel == retained.channel else {
                        throw MacServerError("Use the staged updater to change the release channel of retained state.")
                    }
                }
                if let pin, AppVersion(pin) != AppVersion(manifest.version) {
                    throw MacServerError("The verified release does not match the pinned version.")
                }
                return manifest
            }, verifyServer: verifyInstalled, verifyManager: verifyManager, authorizeRepair: authorizeRepair,
            legacyLayout: !generationLayout, managed: paths.managed
        )
        return payload.manifest
    }

    private func activation(for installation: Installation, paths: Paths) -> MacServerActivation {
        var runtime = context.activationRuntime ?? supervisor(paths).activationRuntime(startup: installation.startup, enabled: installation.enabled)
        if runtime.coldStart == nil {
            runtime.coldStart = { generation in
                guard let manifest = generation.manifest else { throw MacServerError("The staged server manifest is missing.") }
                var trial = installation
                trial.manifest = manifest
                trial.usesGenerationDirectory = MacServerProvenance.payloadDirectory(of: generation.executable).lastPathComponent == manifest.directoryName
                try start(trial, paths: paths, persist: true, requireCandidateOwner: true)
            }
        }
        return MacServerActivation(file: paths.activationJournal, uid: paths.managerUID, runtime: runtime,
            verify: { generation in
                guard let manifest = generation.manifest,
                      [false, true].contains(where: {
                          MacServerProvenance.isServer(generation.executable, in: paths.payload(manifest, generationLayout: $0))
                      }) else {
                    throw MacServerError("The update journal points outside this instance’s verified payloads.")
                }
                let manager = MacServerProvenance.manager(beside: generation.executable)
                try checkPayload(generation.executable, paths: paths)
                try checkPayload(manager, paths: paths)
                try MacServerProvenance.checkDigest(generation.executable, manifest: manifest)
                try verifyInstalled(generation.executable, manifest)
                try MacServerProvenance.checkManagerDigest(manager, manifest: manifest)
                try verifyManager(manager)
            }, commit: { generation in
                guard var saved = try load(paths), saved.instanceID == installation.instanceID,
                      let manifest = generation.manifest else {
                    throw MacServerError("The server installation record changed during activation.")
                }
                saved.manifest = manifest
                saved.startupPending = false
                saved.usesGenerationDirectory = MacServerProvenance.payloadDirectory(of: generation.executable).lastPathComponent == manifest.directoryName
                if context.activationRuntime == nil {
                    try supervisor(paths).prepareFutureOwner(executable: generation.executable, manifest: manifest,
                                                             startup: saved.startup, enabled: saved.enabled)
                    try writeAutomaticUpdateJob(saved, paths: paths, startMissing: false)
                }
                try save(saved, paths: paths)
            })
    }

    private func update(_ options: Options, paths: Paths, installation: Installation) throws -> Installation {
        guard installation.installed else {
            throw MacServerError("Run install with a verified release before updating this instance.")
        }
        let channel = try options.values["--channel"].map { value in
            guard let channel = UpdateCheck.Channel(rawValue: value) else { throw MacServerError("Choose --channel stable or beta.") }
            return channel
        }
        let automatic = options.flags.contains("--automatic")
        let activate = activation(for: installation, paths: paths)
        let history = try activate.read()
        let repair = history.flatMap { $0.phase == .repair ? $0 : nil }
        let previous = MacServerActivation.Generation(
            executable: try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true),
            manifest: installation.manifest)
        let manifest = try provision(paths, from: options.values["--source-app"], expected: nil,
                                     pin: installation.pinnedVersion, generationLayout: true) { candidate, source in
            try MacServerActivation.checkPolicy(current: installation.manifest, candidate: candidate,
                automatic: automatic, automaticAllowed: installation.automaticActivation,
                pin: installation.pinnedVersion, explicitChannel: channel)
            switch ServerSwitchBack.verdict(
                currentVersion: installation.manifest.version, targetVersion: candidate.version, target: source,
                restoreDirectory: paths.state.appendingPathComponent("restore", isDirectory: true)) {
            case .goAhead: break
            case .wait(let reason): throw MacServerError(reason)
            case .confirm(_, let message):
                guard options.flags.contains("--confirm-switch-back") else {
                    throw MacServerError(message + " Repeat with --confirm-switch-back to switch back.")
                }
            }
        }
        if automatic, history?.failedCandidate == manifest {
            throw MacServerError("This verified release needs a manual retry after a previous server update failed.")
        }
        guard manifest != installation.manifest || repair != nil else {
            var selected = installation
            if selected.startupPending == true {
                try start(selected, paths: paths, persist: true)
                selected.startupPending = false
                try save(selected, paths: paths)
            }
            return selected
        }
        let candidate = MacServerActivation.Generation(
            executable: try paths.server(manifest, generationLayout: true),
            manifest: manifest)
        if context.checkActivationCredentials {
            try MacServerSupervisor.checkCredentials(in: paths.state, server: candidate.executable, fileKeysAllowed: !paths.managed)
        }
        let live = try activate.runtime.observe()
        if let repair {
            try activate.repair(candidate, using: repair)
        } else if let owner = live.owner {
            try activate.activate(candidate, replacing: previous, owner: owner)
        } else {
            guard live.frontend == nil else {
                throw MacServerError("This server has legacy terminal sessions. Keep them on this release until they finish, then retry the server update.")
            }
            try activate.verify(candidate)
            try MacServerSupervisor.requireSessionOwner(candidate.executable, managedOwner: paths.managed ? paths.owner.uid : nil)
            if installation.enabled {
                try activate.activateCold(candidate, replacing: previous, recoveringRetiredUpdate: history?.phase == .retired)
            } else {
                // An inactive job must not later start a generation it no longer owns.
                try supervisor(paths).removeInactiveFrontend(startup: installation.startup, enabled: installation.enabled)
                try activate.commit(candidate)
            }
        }
        let selected = try load(paths) ?? installation
        if live.owner != nil, context.activationRuntime == nil {
            scheduleAutomaticUpdates(selected, paths: paths)
        }
        do {
            let history = try activate.read()
            try supervisor(paths).prunePayloads(retaining: [candidate, previous] + (history.map { [$0.previous, $0.candidate] } ?? []),
                                                startup: selected.startup)
        } catch {
            MacServerProvenance.logCleanup("inspect obsolete server payloads", path: paths.payloads, error: error)
        }
        return selected
    }

    private func start(_ installation: Installation, paths: Paths, persist: Bool, enable: Bool = false,
                       requireCandidateOwner: Bool = false) throws {
        if let testStart = context.activationRuntime?.coldStart {
            try testStart(.init(executable: paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true),
                               manifest: installation.manifest))
            scheduleAutomaticUpdates(installation, paths: paths, persist: persist)
            return
        }
        try MacServerFiles.directory(paths.state, owner: paths.owner.uid, group: paths.owner.gid, create: false)
        let server = try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
        let manager = paths.payload(installation.manifest, generationLayout: installation.usesGenerationDirectory == true).appendingPathComponent(MacServerProvenance.managerName)
        try checkPayload(server, paths: paths)
        try checkPayload(manager, paths: paths)
        try verifyInstalled(server, installation.manifest)
        try MacServerProvenance.checkManagerDigest(manager, manifest: installation.manifest)
        try verifyManager(manager)
        try MacServerSupervisor.checkCredentials(in: paths.state, server: server, fileKeysAllowed: !paths.managed)
        if installation.startup != .manual {
            try MacServerSupervisor.requireSessionOwner(server, managedOwner: paths.managed ? paths.owner.uid : nil)
        }
        try supervisor(paths).start(executable: server, manifest: installation.manifest,
                                    startup: installation.startup, persist: persist, enable: enable,
                                    requireCandidateOwner: requireCandidateOwner)
        scheduleAutomaticUpdates(installation, paths: paths, persist: persist)
    }

    private func reconcileRestartGeneration(_ installation: Installation, paths: Paths) -> String? {
        guard context.activationRuntime == nil else { return nil }
        do {
            let executable = try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
            try supervisor(paths).reconcileInactiveOwner(executable: executable, startup: installation.startup, enabled: installation.enabled)
        } catch {
            Logger(subsystem: MacServerProvenance.appIdentifier, category: "server-updates")
                .error("Could not reconcile owner startup for \(paths.instance, privacy: .public). \(error.localizedDescription, privacy: .private)")
            return "Session owner startup could not be reconciled. Check server status again or run repair --action startup."
        }
        do {
            try writeAutomaticUpdateJob(installation, paths: paths, startMissing: false)
        } catch {
            Logger(subsystem: MacServerProvenance.appIdentifier, category: "server-updates")
                .error("Could not reconcile update polling for \(paths.instance, privacy: .public). \(error.localizedDescription, privacy: .private)")
            return "Automatic update polling could not be restored. Check server status again or run repair --action startup."
        }
        return nil
    }

    private func writeAutomaticUpdateJob(_ installation: Installation, paths: Paths, startMissing: Bool,
                                         persist: Bool? = nil) throws {
        guard installation.automaticActivation, installation.pinnedVersion == nil, !paths.managed else { return }
        let manager = paths.payload(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
            .appendingPathComponent(MacServerProvenance.managerName)
        try checkPayload(manager, paths: paths)
        try MacServerProvenance.checkManagerDigest(manager, manifest: installation.manifest)
        try verifyManager(manager)
        try supervisor(paths).scheduleUpdatePolling(manager: manager, startup: (persist ?? installation.enabled) ? installation.startup : .manual,
                                                    startMissing: startMissing)
    }

    private func scheduleAutomaticUpdates(_ installation: Installation, paths: Paths, persist: Bool? = nil) {
        do {
            try writeAutomaticUpdateJob(installation, paths: paths, startMissing: true, persist: persist)
        } catch {
            Logger(subsystem: MacServerProvenance.appIdentifier, category: "server-updates")
                .error("Automatic update startup failed for \(paths.instance, privacy: .public). \(error.localizedDescription, privacy: .private)")
        }
    }

    private func checkPayload(_ url: URL, paths: Paths) throws {
        let mode: mode_t = paths.managed ? 0o755 : 0o700
        try MacServerFiles.directory(paths.payloads, owner: paths.managerUID, group: paths.managerGID, mode: mode, create: false)
        try MacServerFiles.directory(MacServerProvenance.payloadDirectory(of: url), owner: paths.managerUID,
                                     group: paths.managerGID, mode: mode, create: false)
        try MacServerFiles.payload(url, owner: paths.managerUID, mode: mode)
    }

    private func prepareOwnerDirectory(_ url: URL, paths: Paths, repair: Bool = false) throws {
        if paths.managed, try MacServerFiles.exists(url) {
            try MacServerFiles.finishOwnerDirectory(url, owner: paths.owner.uid, group: paths.owner.gid)
        }
        if repair { try MacServerFiles.repairDirectory(url, owner: paths.owner.uid) }
        else { try MacServerFiles.directory(url, owner: paths.owner.uid, group: paths.owner.gid) }
    }

    private func operate(_ options: Options, paths: Paths, installation: inout Installation,
                         coldRepair: MacServerActivation.Record?) throws {
        let supervisor = supervisor(paths)
        if options.command == "status" { return }
        guard installation.installed || options.command == "uninstall" else {
            throw MacServerError("This server was uninstalled. Its state is retained. Run install with a verified release.")
        }
        switch options.command {
        case "run":
            guard installation.startup == .manual, !paths.managed else {
                throw MacServerError("Foreground run is available only for a personal manual instance. Use start for a login or unattended instance.")
            }
            let server = try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
            try verifyInstalled(server, installation.manifest)
            scheduleAutomaticUpdates(installation, paths: paths)
            try MacServerSupervisor.runEntry(try supervisor.entryArguments(executable: server, manifest: installation.manifest,
                                                                       role: .foreground))
        case "start":
            try start(installation, paths: paths, persist: installation.enabled)
            installation.startupPending = false
            try save(installation, paths: paths)
        case "stop", "disable", "uninstall":
            if options.command == "uninstall", !installation.installed, installation.removalPending != true,
               !options.flags.contains("--erase") { return }
            try supervisor.stop(startup: installation.startup, confirmed: options.flags.contains("--confirm-stop"),
                                coldRepair: coldRepair)
            if installation.automaticActivation {
                try supervisor.stopUpdatePolling(startup: installation.startup, remove: options.command != "stop")
            }
            if options.command != "stop" {
                try supervisor.removeRegistration(startup: installation.startup)
                installation.enabled = false
                installation.startupPending = false
                if options.command == "uninstall" {
                    installation.installed = false
                    installation.removalPending = true
                    installation.erasePending = installation.erasePending == true || options.flags.contains("--erase")
                }
                try save(installation, paths: paths)
                if options.command == "uninstall" {
                    try MacServerFiles.removeIfPresent(paths.payloads)
                    try MacServerFiles.removeIfPresent(paths.activationJournal)
                    if installation.erasePending == true {
                        try eraseState(paths)
                        installation.erased = true
                    }
                    installation.removalPending = false
                    installation.erasePending = false
                    try save(installation, paths: paths)
                }
            } else if installation.startupPending == true {
                installation.startupPending = false
                try save(installation, paths: paths)
            }
        case "repair":
            switch options.values["--action"] {
            case "payload":
                _ = try provision(paths, from: options.values["--source-app"], expected: installation.manifest,
                                  pin: installation.pinnedVersion, repair: true,
                                  generationLayout: installation.usesGenerationDirectory == true)
            case "permissions":
                try prepareOwnerDirectory(paths.state, paths: paths, repair: true)
                if try MacServerFiles.exists(paths.runtime) {
                    try prepareOwnerDirectory(paths.runtime, paths: paths, repair: true)
                }
            case "startup":
                let persist = installation.startup != .manual
                try start(installation, paths: paths, persist: persist, enable: true)
                installation.enabled = persist
                installation.startupPending = false
                try save(installation, paths: paths)
            case "credentials":
                let executable = try paths.server(installation.manifest, generationLayout: installation.usesGenerationDirectory == true)
                try checkPayload(executable, paths: paths)
                try verifyInstalled(executable, installation.manifest)
                try MacServerSupervisor.checkCredentials(in: paths.state, server: executable, fileKeysAllowed: !paths.managed)
            default:
                throw MacServerError("Choose --action payload, permissions, startup or credentials.")
            }
        default:
            throw MacServerError(Options.usage)
        }
    }

    private func eraseState(_ paths: Paths) throws {
        guard try MacServerFiles.exists(paths.state) else { return }
        try MacServerFiles.check(paths.state, owner: paths.owner.uid, type: S_IFDIR, forbidden: 0o077)
        if paths.managed {
            // Never traverse a user-writable tree with administrator privileges.
            try ApplicationUpdate.run("/usr/bin/sudo", ["-n", "-u", "#\(paths.owner.uid)", "--",
                                                       "/usr/bin/find", "-x", paths.state.path, "-mindepth", "1", "-delete"], timeout: 30)
            guard rmdir(paths.state.path) == 0 else { throw MacServerFiles.system("erase the empty owner state directory") }
        } else {
            try MacServerFiles.removeIfPresent(paths.state)
        }
        // Its immutable receipt is retained for audit and to avoid reusing an erased identifier.
        if try MacServerFiles.exists(paths.state) {
            throw MacServerError("The owner could not erase the state directory. Have the owner check its permissions and retry.")
        }
    }

    struct Options {
        static func isInstanceName(_ name: String) -> Bool { name.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,31}/) != nil }

        static let usage = """
        Usage: MyTermServerManager <install|update|status|start|run|stop|disable|repair|uninstall> --instance NAME [--owner USER]
          install [--source-app /path/myterm.app] [--startup manual|login|unattended] [--pin VERSION|--no-auto-update|--reset-update-policy]
          update [--source-app /path/myterm.app] [--channel stable|beta] [--automatic] [--confirm-switch-back]
          run               Run a personal manual instance in the foreground.
          stop|disable      Add --confirm-stop to end any active terminal sessions.
          repair --action payload|permissions|startup|credentials [--source-app /path/myterm.app]
          uninstall [--confirm-stop] [--erase]  Retains state and enrollment keys unless explicitly erased.
        \(MacServerCommand.usage.replacingOccurrences(of: "Usage: ", with: "       "))
        MyTermServerManager update-bundled --namespace /path/to/workspaces --current-app /path/myterm.app --source-app /path/myterm.app [--channel stable|beta] [--confirm-switch-back]
        MyTermServerManager sync-bundled --namespace /path/to/workspaces --source-app /path/myterm.app
        """
        let command: String
        let instance: String
        let values: [String: String]
        let flags: Set<String>

        init(_ arguments: [String]) throws {
            guard let command = arguments.first,
                  ["install", "update", "status", "start", "run", "stop", "disable", "repair", "uninstall"].contains(command) else {
                throw MacServerError(Self.usage)
            }
            let valueOptions: Set<String> = switch command {
            case "install": ["--startup", "--pin", "--source-app"]
            case "update": ["--channel", "--source-app"]
            case "repair": ["--action", "--source-app"]
            default: []
            }
            let flagOptions: Set<String> = switch command {
            case "install": ["--no-auto-update", "--reset-update-policy"]
            case "update": ["--automatic", "--confirm-switch-back"]
            case "uninstall": ["--confirm-stop", "--erase"]
            case "stop", "disable": ["--confirm-stop"]
            default: []
            }
            var values: [String: String] = [:]
            var flags: Set<String> = []
            var pending = arguments.dropFirst().makeIterator()
            while let option = pending.next() {
                if flagOptions.contains(option), flags.insert(option).inserted { continue }
                guard option == "--instance" || option == "--owner" || valueOptions.contains(option),
                      values[option] == nil, let value = pending.next(), !value.hasPrefix("--") else {
                    throw MacServerError(Self.usage)
                }
                values[option] = value
            }
            guard let instance = values["--instance"], Self.isInstanceName(instance) else {
                throw MacServerError("Choose --instance NAME using up to 32 lowercase letters, digits or hyphens.")
            }
            if let owner = values["--owner"], owner.wholeMatch(of: /[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}/) == nil {
                throw MacServerError("Choose an existing macOS short account name for --owner.")
            }
            self.command = command
            self.instance = instance
            self.values = values
            self.flags = flags
        }
    }
}
