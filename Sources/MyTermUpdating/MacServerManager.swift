import CryptoKit
import Darwin
import Foundation
import MyTermCore

public struct MacServerManager {
    enum Startup: String, Codable {
        case manual, login, unattended
    }

    struct Context {
        var personalRoot: URL?
        var managedRoot = URL(fileURLWithPath: "/Library/Application Support/MyTerm Server")
        var runtimeRoot: URL?
        var bundledApp: URL?
        var launchctl: ([String]) throws -> Data = MacServerSupervisor.systemLaunchctl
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
    }

    private struct Installation: Codable {
        var schema = 1
        let instanceID: UUID
        let ownerUID: uid_t
        let startup: Startup
        let automaticActivation: Bool
        let pinnedVersion: String?
        let manifest: MacServerProvenance.Manifest
        var enabled: Bool
        var installed: Bool
        var erased: Bool?
        var startupPending: Bool?
        var removalPending: Bool?
        var erasePending: Bool?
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
            self.home = URL(fileURLWithPath: String(cString: home)).resolvingSymlinksInPath()
        }
    }

    struct Paths {
        let instance: String
        let owner: Owner
        let managed: Bool
        let root: URL
        let runtime: URL
        let label: String
        var state: URL { root.appendingPathComponent("state") }
        var config: URL { root.appendingPathComponent("installation.json") }
        var payloads: URL { root.appendingPathComponent("payloads") }
        var publicSocket: URL { runtime.appendingPathComponent("terminal.sock") }
        var domain: String { managed ? "system" : "gui/\(owner.uid)" }
        var managerUID: uid_t { managed ? 0 : owner.uid }
        var managerGID: gid_t { managed ? 0 : owner.gid }

        func payload(_ manifest: MacServerProvenance.Manifest) -> URL {
            payloads.appendingPathComponent(manifest.serverSHA256)
        }

        func plist(_ startup: Startup, label: String) -> URL {
            switch startup {
            case .manual: root.appendingPathComponent("\(label).plist")
            case .login: owner.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
            case .unattended: URL(fileURLWithPath: "/Library/LaunchDaemons/\(label).plist")
            }
        }
    }

    private let context: Context
    private let verifySource: (URL) throws -> MacServerProvenance.Manifest
    private let verifyInstalled: (URL, MacServerProvenance.Manifest) throws -> Void
    private let verifyManager: (URL) throws -> Void

    public init() {
        self.init(context: .init(), verifySource: MacServerProvenance.verifyDistributionApp,
                  verifyInstalled: MacServerProvenance.verifyInstalledServer,
                  verifyManager: { try MacServerProvenance.verifyExecutable($0, identifier: MacServerProvenance.managerIdentifier) })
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
        if arguments.first == "--service-entry" {
            try MacServerSupervisor.runEntry(Array(arguments.dropFirst()))
            return nil
        }
        let options = try Options(arguments)
        let paths = try paths(for: options)
        let creates = options.command == "install"
        try prepareRoot(paths, create: creates)
        let lock = try MacServerFiles.lock(paths.root.appendingPathComponent("manager.lock"), owner: paths.managerUID)
        defer { close(lock) }
        let previous = try load(paths)
        var installation: Installation
        if creates {
            installation = try install(options, paths: paths, previous: previous)
        } else {
            guard let previous else {
                throw MacServerError("This MyTerm server instance is missing. Run install with a verified release.")
            }
            installation = previous
            try operate(options, paths: paths, installation: &installation)
        }
        let peers = installation.installed ? try supervisor(paths).peers() : .init()
        let payload = paths.payload(installation.manifest)
        let status = Status(instance: paths.instance, instanceID: installation.instanceID, ownerUID: paths.owner.uid,
                            startup: installation.startup.rawValue, enabled: installation.enabled,
                            installed: installation.installed, running: peers.running, frontendPID: peers.frontend,
                            sessionOwnerPID: peers.owner, stateDirectory: paths.state,
                            socketPath: paths.publicSocket.path,
                            executable: payload.appendingPathComponent(MacServerProvenance.serverName),
                            manager: payload.appendingPathComponent(MacServerProvenance.managerName),
                            version: installation.manifest.version, build: installation.manifest.build,
                            channel: installation.manifest.channel, payloadSHA256: installation.manifest.serverSHA256,
                            automaticActivation: installation.automaticActivation,
                            pinnedVersion: installation.pinnedVersion)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(status)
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
        let hash = SHA256.hash(data: Data(root.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        let runtime: URL
        if managed {
            runtime = base.appendingPathComponent(".r" + hash.prefix(20))
        } else {
            let temporary = try context.runtimeRoot ?? Self.ownerTemporaryDirectory(owner.uid)
            runtime = temporary.appendingPathComponent(".m" + hash.prefix(20))
        }
        return Paths(instance: options.instance, owner: owner, managed: managed, root: root,
                     runtime: runtime,
                     label: MacServerProvenance.appIdentifier + ".local-terminal." + hash)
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
        MacServerSupervisor(paths, launchctl: context.launchctl)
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
        let pin = options.values["--pin"] ?? retained?.pinnedVersion
        if let pin, AppVersion(pin) == nil { throw MacServerError("Choose a version such as 1.2.3 for --pin.") }
        let automatic = pin == nil && !paths.managed && !options.flags.contains("--no-auto-update")
            && (retained?.automaticActivation ?? true)
        if let previous, previous.installed {
            guard previous.startup == startup, previous.automaticActivation == automatic,
                  previous.pinnedVersion == pin else {
                throw MacServerError("This instance already has a startup mode and update policy. Uninstall while retaining its state before changing them.")
            }
        }
        let manifest = try provision(paths, from: options.values["--source-app"],
                                     expected: previous?.installed == true ? previous?.manifest : nil,
                                     retained: retained?.manifest, pin: pin)
        try prepareOwnerDirectory(paths.state, paths: paths)
        if paths.managed { try prepareOwnerDirectory(paths.runtime, paths: paths) }
        var result = Installation(instanceID: previous?.erased == true ? UUID() : (previous?.instanceID ?? UUID()),
                                  ownerUID: paths.owner.uid,
                                  startup: startup, automaticActivation: automatic, pinnedVersion: pin,
                                  manifest: manifest, enabled: startup != .manual, installed: true)
        if let previous, previous.installed { result.enabled = previous.enabled }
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
                           repair: Bool = false) throws -> MacServerProvenance.Manifest {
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
            }, verifyServer: verifyInstalled, verifyManager: verifyManager, authorizeRepair: authorizeRepair
        )
        return payload.manifest
    }

    private func start(_ installation: Installation, paths: Paths, persist: Bool, enable: Bool = false) throws {
        try MacServerFiles.directory(paths.state, owner: paths.owner.uid, group: paths.owner.gid, create: false)
        let server = paths.payload(installation.manifest).appendingPathComponent(MacServerProvenance.serverName)
        let manager = paths.payload(installation.manifest).appendingPathComponent(MacServerProvenance.managerName)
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
                                    startup: installation.startup, persist: persist, enable: enable)
    }

    private func checkPayload(_ url: URL, paths: Paths) throws {
        let mode: mode_t = paths.managed ? 0o755 : 0o700
        try MacServerFiles.directory(paths.payloads, owner: paths.managerUID, group: paths.managerGID, mode: mode, create: false)
        try MacServerFiles.directory(url.deletingLastPathComponent(), owner: paths.managerUID, group: paths.managerGID, mode: mode, create: false)
        try MacServerFiles.payload(url, owner: paths.managerUID, mode: mode)
    }

    private func prepareOwnerDirectory(_ url: URL, paths: Paths, repair: Bool = false) throws {
        if paths.managed, try MacServerFiles.exists(url) {
            try MacServerFiles.finishOwnerDirectory(url, owner: paths.owner.uid, group: paths.owner.gid)
        }
        if repair { try MacServerFiles.repairDirectory(url, owner: paths.owner.uid) }
        else { try MacServerFiles.directory(url, owner: paths.owner.uid, group: paths.owner.gid) }
    }

    private func operate(_ options: Options, paths: Paths, installation: inout Installation) throws {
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
            let server = paths.payload(installation.manifest).appendingPathComponent(MacServerProvenance.serverName)
            try verifyInstalled(server, installation.manifest)
            try MacServerSupervisor.runEntry(supervisor.entryArguments(executable: server, manifest: installation.manifest,
                                                                       role: .foreground))
        case "start":
            try start(installation, paths: paths, persist: installation.enabled)
            installation.startupPending = false
            try save(installation, paths: paths)
        case "stop", "disable", "uninstall":
            if options.command == "uninstall", !installation.installed, installation.removalPending != true,
               !options.flags.contains("--erase") { return }
            try supervisor.stop(startup: installation.startup, confirmed: options.flags.contains("--confirm-stop"))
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
                                  pin: installation.pinnedVersion, repair: true)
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
                let executable = paths.payload(installation.manifest).appendingPathComponent(MacServerProvenance.serverName)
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
        static let usage = """
        Usage: MyTermServerManager <install|status|start|run|stop|disable|repair|uninstall> --instance NAME [--owner USER]
          install [--source-app /path/myterm.app] [--startup manual|login|unattended] [--pin VERSION|--no-auto-update]
          run               Run a personal manual instance in the foreground.
          stop|disable      Add --confirm-stop to end any active terminal sessions.
          repair --action payload|permissions|startup|credentials [--source-app /path/myterm.app]
          uninstall [--confirm-stop] [--erase]  Retains state and enrollment keys unless explicitly erased.
        """
        let command: String
        let instance: String
        let values: [String: String]
        let flags: Set<String>

        init(_ arguments: [String]) throws {
            guard let command = arguments.first,
                  ["install", "status", "start", "run", "stop", "disable", "repair", "uninstall"].contains(command) else {
                throw MacServerError(Self.usage)
            }
            let valueOptions: Set<String> = switch command {
            case "install": ["--startup", "--pin", "--source-app"]
            case "repair": ["--action", "--source-app"]
            default: []
            }
            let flagOptions: Set<String> = switch command {
            case "install": ["--no-auto-update"]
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
            guard let instance = values["--instance"], instance.wholeMatch(of: /[a-z0-9][a-z0-9-]{0,31}/) != nil else {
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
