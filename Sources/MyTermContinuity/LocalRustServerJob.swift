import Foundation

/// The launchd job of the server that owns this profile's terminals.
///
/// The app and the updater both write it, from this one definition, so neither can undo the other.
public struct LocalRustServerJob: Sendable {
    public let location: LocalRustWorkspaceServerLocation
    private let home: URL
    private let loginStartAllowed: Bool

    public init(location: LocalRustWorkspaceServerLocation, loginStartAllowed: Bool = true,
                home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.location = location
        self.loginStartAllowed = loginStartAllowed
        self.home = home.resolvingSymlinksInPath()
    }

    /// A profile outside the home folder is temporary. A login item for it would start a server
    /// for a folder that is gone by the next login.
    public var supportsLoginStart: Bool {
        loginStartAllowed && location.namespace.path.hasPrefix(home.path + "/")
    }

    public var startsAtLogin: Bool {
        supportsLoginStart && !FileManager.default.fileExists(atPath: optOut.path)
    }

    private var optOut: URL { location.namespace.appendingPathComponent("server-login-start.disabled") }

    public var loginFile: URL {
        home.appendingPathComponent("Library/LaunchAgents/\(location.label).plist")
    }

    /// Where the definition lives without a login start. launchd never reads this folder itself.
    public var runtimeFile: URL { location.runtime.appendingPathComponent("service.plist") }

    public var file: URL { startsAtLogin ? loginFile : runtimeFile }

    private var logDirectory: URL { location.namespace.appendingPathComponent("server-logs", isDirectory: true) }

    /// Kept with the profile: launchd cannot open a log in a folder a restart removed.
    public var errorLog: URL { logDirectory.appendingPathComponent("service.stderr") }

    public func definition(executable: URL, socketPath: String, label: String? = nil,
                           association: [String]?) throws -> Data {
        var definition: [String: Any] = [
            "Label": label ?? location.label,
            "ProgramArguments": [executable.path, socketPath],
            "RunAtLoad": true,
            // A clean exit is deliberate, such as a reload, so only a failure is started again.
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            // Every shell a pane runs descends from this job. Without a type launchd treats it as
            // a background daemon and caps it, and everything it starts, at Utility priority.
            "ProcessType": "Interactive",
            "StandardErrorPath": errorLog.path,
            // Saved panes must outlive a restart, and the runtime directory is under /private/tmp.
            "EnvironmentVariables": ["MYTERM_RESTORE_DIRECTORY": location.restoreDirectory.path],
        ]
        if let association { definition["AssociatedBundleIdentifiers"] = association }
        #if MYTERM_ISOLATED_RUST_WORKSPACES && MYTERM_TEST_RELAY_HOOK
        // launchd gives a job none of the app's environment, and a local run needs its server on
        // the same relay and temporary folder as the app.
        var environment = ["MYTERM_RESTORE_DIRECTORY": location.restoreDirectory.path]
        for name in ["MYTERM_TEST_RELAY_ADDRESS", "MYTERM_TEST_RELAY_CA", "TMPDIR"] {
            environment[name] = ProcessInfo.processInfo.environment[name]
        }
        definition["EnvironmentVariables"] = environment
        #endif
        return try PropertyListSerialization.data(fromPropertyList: definition, format: .xml, options: 0)
    }

    /// Saves the definition where the current choice says it belongs and removes the other copy,
    /// so there is never a second definition to disagree with it.
    public func write(_ data: Data) throws {
        let target = file
        let files = FileManager.default
        try files.createDirectory(at: logDirectory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        // The server refuses a socket folder others can read.
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: target == runtimeFile ? 0o700 : 0o755])
        if try contents(of: target) != data {
            try data.write(to: target, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        }
        guard supportsLoginStart else { return }
        let other = target == loginFile ? runtimeFile : loginFile
        if files.fileExists(atPath: other.path) { try files.removeItem(at: other) }
    }

    /// The choice, made under the lock that startup and updates hold while they write the job.
    public func setStartsAtLoginReserving(_ enabled: Bool) throws {
        let lock = try location.reserveFrontendRegistration(waiting: 5)
        defer { close(lock) }
        try setStartsAtLogin(enabled)
    }

    /// Whether this is what releases before the login start wrote. Such a job may be serving shells,
    /// so only the move that checks their owner replaces it.
    public func isFromBeforeLoginStart(_ data: Data) -> Bool {
        guard supportsLoginStart,
              let definition = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return definition["Label"] as? String == location.label && definition["KeepAlive"] == nil
    }

    /// The program a saved definition starts, or nil when there is no definition.
    public func program(of file: URL) throws -> URL? {
        guard let data = try contents(of: file),
              let definition = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let path = (definition["ProgramArguments"] as? [String])?.first else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The bytes of a definition, or nil when there is none.
    public func contents(of file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    /// Moves the definition. A job launchd has already loaded is not touched, so nothing restarts.
    public func setStartsAtLogin(_ enabled: Bool) throws {
        guard supportsLoginStart else { return }
        let current = try contents(of: file)
        let files = FileManager.default
        if enabled {
            if files.fileExists(atPath: optOut.path) { try files.removeItem(at: optOut) }
        } else {
            try files.createDirectory(at: location.namespace, withIntermediateDirectories: true)
            try Data().write(to: optOut, options: .atomic)
        }
        if let current {
            try files.createDirectory(at: location.runtime, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try write(current)
        }
    }
}
