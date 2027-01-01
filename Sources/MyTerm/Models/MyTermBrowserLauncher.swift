import Foundation
import CryptoKit
import os
import MyTermCore

enum MyTermBrowserLauncher {
    static let workspaceIDEnvironmentKey = "MYTERM_WORKSPACE_ID"
    static let tabIDEnvironmentKey = "MYTERM_TAB_ID"
    static let paneIDEnvironmentKey = "MYTERM_PANE_ID"
    /// The server brings a pane's agent back by itself, and reads this to leave it alone.
    static let resumeAgentsEnvironmentKey = "MYTERM_RESUME_AGENTS"
    static let zdotdirEnvironmentKey = "ZDOTDIR"
    static let resourceDirectoryEnvironmentKey = "MYTERM_RESOURCE_DIR"
    static let originalZDOTDIREnvironmentKey = "MYTERM_ORIGINAL_ZDOTDIR"
    static let zshCommonShimFileName = "_myterm_common"
    /// The first line of `Resources/zsh/_myterm_common`. It is the shim directory's identity, so
    /// another MyTerm's copy is recognised wherever it lives, and a user's own ZDOTDIR that merely
    /// holds a file of the same name is not.
    static let zshShimMarker = "# MyTerm zsh shim"
    static let bashEnvironmentFileName = "myterm-bash-env"
    /// The first line of `Resources/myterm-bash-env`. It is the file's identity, so a shim reached
    /// through a symlink or copied under another name is still recognised as one.
    static let bashEnvironmentShimMarker = "# MyTerm BASH_ENV shim"
    static let claudePluginDirectoriesEnvironmentKey = "CLAUDE_CODE_PLUGIN_DIRS"
    /// Claude watches a plugin folder named in `CLAUDE_CODE_PLUGIN_DIRS` for edits, and while it
    /// watches one it prints each skipped hook in the transcript. The staged mod never changes in
    /// place, and a higher-tier plugin such as an organization's security plugin skips some of its
    /// hooks on every turn, so MyTerm turns the watch off. The lines still reach Claude's debug log.
    static let claudePluginWatchEnvironmentKey = "CLAUDE_CODE_PLUGIN_DIR_WATCH"
    static let claudeActivityModName = "myterm-claude-activity"
    /// The files that make up the Claude activity mod. Claude writes type declarations beside
    /// a mod it loads, so only these are copied and the signed bundle stays untouched.
    static let claudeActivityModFiles = [".claude-plugin/plugin.json", "hooks/hooks.json", "hooks/register.js"]
    static let workspaceRouteScheme = "myterm"
    static let workspaceRouteHost = "browser"

    struct BrowserDestination: Equatable {
        let workspaceID: WorkspaceID
        let tabID: TabID?
        let paneID: PaneID?
        let url: URL

        init(workspaceID: WorkspaceID, tabID: TabID? = nil, paneID: PaneID? = nil, url: URL) {
            self.workspaceID = workspaceID
            self.tabID = tabID
            self.paneID = paneID
            self.url = url
        }
    }

    static func executableURL(
        resourceURL: URL? = Bundle.main.resourceURL,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let candidate = resourceURL?.appending(path: "myterm-browser", directoryHint: .notDirectory),
              fileManager.isExecutableFile(atPath: candidate.path)
        else {
            return nil
        }
        return candidate
    }

    /// Compose shim variables while preserving the user’s original ZDOTDIR and BASH_ENV for their startup files.
    static func environment(
        executableURL: URL?,
        workspaceID: WorkspaceID? = nil,
        tabID: TabID? = nil,
        paneID: PaneID? = nil,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        resumesAgents: Bool = true,
        zshDirectory: URL? = nil,
        claudeActivityDirectory: URL? = nil
    ) -> [String: String] {
        guard let executableURL else { return [:] }
        let resourceDirectory = executableURL.deletingLastPathComponent().path
        let basePath = baseEnvironment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let zdotdir = zshDirectory?.path ?? "\(resourceDirectory)/zsh"
        var environment = [
            "BASH_ENV": "\(resourceDirectory)/\(bashEnvironmentFileName)",
            "BROWSER": executableURL.path,
            "MYTERM_OPEN_SHIM": "\(resourceDirectory)/open",
            "PATH": "\(resourceDirectory):\(basePath)",
            zdotdirEnvironmentKey: zdotdir,
            resourceDirectoryEnvironmentKey: resourceDirectory,
        ]
        // The same nesting rules as ZDOTDIR below apply to BASH_ENV: prefer the original a parent
        // MyTerm already resolved, and never mirror a MyTerm shim as though it were the user's own
        // file. This matters across bundles too. An app launched from a pane of an older copy
        // inherits that copy's shim, and two shims pointing at each other source one another
        // until bash runs out of stack.
        let originalBashEnvironmentSource = baseEnvironment["MYTERM_ORIGINAL_BASH_ENV"].flatMap { $0.isEmpty ? nil : $0 }
            ?? baseEnvironment["BASH_ENV"]
        if let originalBashEnvironment = originalBashEnvironmentSource, !originalBashEnvironment.isEmpty,
           !isBashEnvironmentShim(atPath: originalBashEnvironment) {
            environment["MYTERM_ORIGINAL_BASH_ENV"] = originalBashEnvironment
        }
        // MyTerm can itself run from inside a MyTerm pane (developing MyTerm in MyTerm), in
        // which case baseEnvironment's ZDOTDIR is already a MyTerm shim directory: this same one,
        // or another build's. Mirroring it as MYTERM_ORIGINAL_ZDOTDIR would point .zshenv at
        // itself, or run the user's files through the other copy's shims, so drop it when it
        // resolves to this shim directory or carries the shim marker.
        // Compare the standardized paths rather than the URLs. A trailing slash makes a file URL a
        // directory URL, which keeps the slash in absoluteString, so two spellings of one directory
        // are unequal as URLs while their paths match.
        //
        // Prefer an existing MYTERM_ORIGINAL_ZDOTDIR over ZDOTDIR as the source. A pane one level
        // further nested (MyTerm-in-MyTerm-in-MyTerm) inherits ZDOTDIR pointing at the parent's own
        // shim directory, not the user's real one — the parent's shim already resolved the true user
        // directory into MYTERM_ORIGINAL_ZDOTDIR before re-pointing ZDOTDIR back at itself for the
        // rest of its own chain. The parent leaves MYTERM_ORIGINAL_ZDOTDIR out for a user with no
        // ZDOTDIR of their own, which is when the marker check on ZDOTDIR does the work.
        let originalZDOTDIRSource = baseEnvironment[originalZDOTDIREnvironmentKey].flatMap { $0.isEmpty ? nil : $0 }
            ?? baseEnvironment[zdotdirEnvironmentKey]
        if let originalZDOTDIR = originalZDOTDIRSource, !originalZDOTDIR.isEmpty,
           URL(fileURLWithPath: originalZDOTDIR).standardizedFileURL.path
             != URL(fileURLWithPath: zdotdir).standardizedFileURL.path,
           !isZshShimDirectory(atPath: originalZDOTDIR) {
            environment[originalZDOTDIREnvironmentKey] = originalZDOTDIR
        }
        let inheritedPluginDirectories = baseEnvironment[claudePluginDirectoriesEnvironmentKey]
        if let claudeActivityDirectory {
            environment[claudePluginDirectoriesEnvironmentKey] = claudePluginDirectories(
                existing: inheritedPluginDirectories, adding: claudeActivityDirectory)
            // A pane does not inherit this process's environment, so a value the user set, to
            // keep developing their own plugins live, is carried over here.
            environment[claudePluginWatchEnvironmentKey] = baseEnvironment[claudePluginWatchEnvironmentKey] ?? "0"
        } else if let inheritedPluginDirectories {
            // Staging failed, so a copy a parent MyTerm staged must not stand in for the one this
            // pane rejected. An empty value is how an override says no plugin directories.
            let kept = userPluginDirectories(inheritedPluginDirectories)
            if kept.count != pluginDirectoryEntries(inheritedPluginDirectories).count {
                environment[claudePluginDirectoriesEnvironmentKey] = kept.joined(separator: ":")
            }
        }
        if let workspaceID {
            environment[workspaceIDEnvironmentKey] = workspaceID.description
        }
        if let tabID {
            environment[tabIDEnvironmentKey] = tabID.description
        }
        if let paneID {
            environment[paneIDEnvironmentKey] = paneID.description
        }
        if !resumesAgents {
            environment[resumeAgentsEnvironmentKey] = "off"
        } else if baseEnvironment[resumeAgentsEnvironmentKey] != nil {
            // Inherited from the pane this app was launched in, whose setting is not this one.
            environment[resumeAgentsEnvironmentKey] = ""
        }
        return environment
    }

    /// Shells may write .zcompdump or other caches into ZDOTDIR long after startup.
    /// A content-addressed private copy preserves the shim chain without mutating signed resources.
    static func preparedEnvironment(
        executableURL: URL?, workspaceID: WorkspaceID? = nil, tabID: TabID? = nil, paneID: PaneID? = nil,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        resumesAgents: Bool = true,
        runtimeDirectory: URL
    ) throws -> [String: String] {
        guard let executableURL else { return [:] }
        // The mod only adds detail on top of Claude's standard hooks, so a staging failure is logged and the terminal starts without it.
        let claudeActivity: URL?
        do {
            claudeActivity = try stageClaudeActivityMod(
                resourceDirectory: executableURL.deletingLastPathComponent(), runtimeDirectory: runtimeDirectory)
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "claude-activity")
                .warning("Could not stage the Claude activity mod in \(runtimeDirectory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            claudeActivity = nil
        }
        let source = executableURL.deletingLastPathComponent().appendingPathComponent("zsh")
        guard FileManager.default.fileExists(atPath: source.appendingPathComponent(".zshenv").path) else {
            return environment(executableURL: executableURL, workspaceID: workspaceID, tabID: tabID,
                               paneID: paneID, baseEnvironment: baseEnvironment, resumesAgents: resumesAgents,
                               claudeActivityDirectory: claudeActivity)
        }
        let names = [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".zlogout", "_myterm_common", "_myterm_startup"]
            .filter { FileManager.default.fileExists(atPath: source.appendingPathComponent($0).path) }
        let contents = try names.map { try Data(contentsOf: source.appendingPathComponent($0)) }
        var hash = SHA256()
        for (name, data) in zip(names, contents) { hash.update(data: Data(name.utf8)); hash.update(data: data) }
        let identity = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let destination = runtimeDirectory.appendingPathComponent(identity, isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
        for (name, data) in zip(names, contents) {
            let url = destination.appendingPathComponent(name)
            if (try? Data(contentsOf: url)) != data {
                try data.write(to: url, options: .atomic)
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        return environment(executableURL: executableURL, workspaceID: workspaceID, tabID: tabID,
                           paneID: paneID, baseEnvironment: baseEnvironment, resumesAgents: resumesAgents, zshDirectory: destination,
                           claudeActivityDirectory: claudeActivity)
    }

    enum ClaudeActivityStagingError: LocalizedError {
        case missingModFile(String)
        case unsafeDestination(String, reason: String)

        var errorDescription: String? {
            switch self {
            case .missingModFile(let name): "the bundled mod is missing \(name)"
            case .unsafeDestination(let path, let reason): "\(path) \(reason)"
            }
        }
    }

    /// Copies the bundled mod to a path named for its contents, so a shipped change gets a fresh
    /// directory. Returns nil only when the bundle carries no mod at all; a partial mod throws.
    /// The runtime directory is writable by anything running as this user, so every path the copy
    /// touches must be a real directory or file this user owns, never a link someone planted.
    static func stageClaudeActivityMod(resourceDirectory: URL, runtimeDirectory: URL) throws -> URL? {
        let source = resourceDirectory.appendingPathComponent(claudeActivityModName, isDirectory: true)
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        var contents: [Data] = []
        for name in claudeActivityModFiles {
            let url = source.appendingPathComponent(name)
            guard files.isReadableFile(atPath: url.path) else { throw ClaudeActivityStagingError.missingModFile(name) }
            contents.append(try Data(contentsOf: url))
        }
        var hash = SHA256()
        for (name, data) in zip(claudeActivityModFiles, contents) { hash.update(data: Data(name.utf8)); hash.update(data: data) }
        let identity = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let destination = runtimeDirectory.appendingPathComponent("\(claudeActivityModName)-\(identity)", isDirectory: true)
        try files.createDirectory(at: runtimeDirectory.deletingLastPathComponent(), withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        // Whoever can replace an entry in the runtime directory can swap the staged mod after it
        // was checked, so the directory itself gets the same checks as everything inside it.
        try securePrivateDirectory(runtimeDirectory)
        try securePrivateDirectory(destination)
        for (name, data) in zip(claudeActivityModFiles, contents) {
            let url = destination.appendingPathComponent(name)
            try securePrivateDirectory(url.deletingLastPathComponent())
            try writePrivateFile(data, to: url)
        }
        return destination
    }

    /// Creates `url` as a 0700 directory, or accepts an existing real directory owned by this user
    /// and tightens its mode. A link, a file, or another user's directory is refused.
    private static func securePrivateDirectory(_ url: URL) throws {
        let files = FileManager.default
        // `attributesOfItem` reads a link itself rather than what it points at.
        if (try? files.attributesOfItem(atPath: url.path)) == nil {
            do {
                try files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            } catch {
                // Another MyTerm sharing this directory may have created it first. What is there
                // now is checked like any existing entry; if nothing is, the failure stands.
                guard (try? files.attributesOfItem(atPath: url.path)) != nil else { throw error }
            }
        }
        let attributes = try files.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw ClaudeActivityStagingError.unsafeDestination(url.path, reason: "is not a plain directory")
        }
        guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
            throw ClaudeActivityStagingError.unsafeDestination(url.path, reason: "is owned by another user")
        }
        try setPermissions(0o700, of: url, current: attributes)
    }

    /// Sets the mode only when it differs. A chmod to the same mode still updates the entry's
    /// change time, and every running Claude watches the staged mod, so a needless one makes each
    /// of them reload it and print a "hooks.json changed" line whenever a pane opens.
    private static func setPermissions(_ mode: Int, of url: URL, current attributes: [FileAttributeKey: Any]) throws {
        guard (attributes[.posixPermissions] as? NSNumber)?.intValue != mode else { return }
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    /// Leaves `url` holding exactly `data` as a 0600 file this user owns. A different file, or a
    /// link, is replaced by renaming a fresh file over it, which never follows the link.
    private static func writePrivateFile(_ data: Data, to url: URL) throws {
        let files = FileManager.default
        if let attributes = try? files.attributesOfItem(atPath: url.path),
           attributes[.type] as? FileAttributeType == .typeRegular,
           (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
           (try? Data(contentsOf: url)) == data {
            try setPermissions(0o600, of: url, current: attributes)
            return
        }
        let update = url.deletingLastPathComponent().appendingPathComponent(".update-\(UUID().uuidString)")
        do {
            try data.write(to: update, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: update.path)
            guard rename(update.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? files.removeItem(at: update)
            throw error
        }
    }

    /// Keeps the user's own plugin directories. A path staged by another MyTerm (this one may run
    /// inside one of its panes) is dropped so Claude never loads two copies of the mod.
    static func claudePluginDirectories(existing: String?, adding directory: URL) -> String {
        (userPluginDirectories(existing ?? "") + [directory.path]).joined(separator: ":")
    }

    private static func pluginDirectoryEntries(_ value: String) -> [String] {
        value.split(separator: ":").map(String.init)
    }

    private static func userPluginDirectories(_ value: String) -> [String] {
        pluginDirectoryEntries(value).filter { !isStagedClaudeActivityMod(path: $0) }
    }

    /// A staged copy is named `<mod>-<sha256 hex>`; a user's own directory that only shares the prefix stays.
    private static func isStagedClaudeActivityMod(path: String) -> Bool {
        let name = URL(fileURLWithPath: path).lastPathComponent
        let prefix = claudeActivityModName + "-"
        guard name.hasPrefix(prefix) else { return false }
        let suffix = name.dropFirst(prefix.count)
        return suffix.count == 64 && suffix.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    /// Whether the directory at `path` is a copy of MyTerm's zsh shim directory, wherever it
    /// lives. The first line of its `_myterm_common` is the identity, so a user's own ZDOTDIR
    /// that happens to hold a helper of that name does not count. The shim performs the same
    /// check before sourcing from `MYTERM_ORIGINAL_ZDOTDIR`; keep the two in step.
    static func isZshShimDirectory(atPath path: String) -> Bool {
        let commonShim = URL(fileURLWithPath: path).appending(path: zshCommonShimFileName, directoryHint: .notDirectory)
        guard let handle = FileHandle(forReadingAtPath: commonShim.path) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 256)) ?? Data()
        let firstLine = head.prefix { $0 != UInt8(ascii: "\n") }
        return String(decoding: firstLine, as: UTF8.self) == zshShimMarker
    }

    /// Whether the file at `path` is a copy of MyTerm's bash shim, wherever it lives and whatever
    /// it is called. The shim's first line is its identity, and reading the file follows symlinks,
    /// so a link to a shim and a renamed copy both count. The shim performs the same check before
    /// sourcing `MYTERM_ORIGINAL_BASH_ENV`; keep the two in step. The basename stays as a fallback
    /// for shims shipped before the marker existed: a released copy's shim is the parent of every
    /// development build launched from one of its panes.
    static func isBashEnvironmentShim(atPath path: String) -> Bool {
        if URL(fileURLWithPath: path).lastPathComponent == bashEnvironmentFileName {
            return true
        }
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 256)) ?? Data()
        let firstLine = head.prefix { $0 != UInt8(ascii: "\n") }
        return String(decoding: firstLine, as: UTF8.self) == bashEnvironmentShimMarker
    }

    static func browserRoute(
        for workspaceID: WorkspaceID,
        tabID: TabID? = nil,
        paneID: PaneID? = nil,
        url: URL
    ) -> URL? {
        guard isWebURL(url) else { return nil }
        let payload = Data(url.absoluteString.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        var components = URLComponents()
        components.scheme = workspaceRouteScheme
        components.host = workspaceRouteHost
        if let tabID, let paneID {
            components.path = "/\(workspaceID.description)/\(tabID.description)/\(paneID.description)"
        } else {
            components.path = "/\(workspaceID.description)"
        }
        components.queryItems = [URLQueryItem(name: "url", value: payload)]
        return components.url
    }

    static func browserDestination(from route: URL) -> BrowserDestination? {
        guard let components = URLComponents(url: route, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == workspaceRouteScheme,
              components.host?.lowercased() == workspaceRouteHost,
              components.port == nil,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              case let pathComponents = components.path.split(separator: "/", omittingEmptySubsequences: true),
              pathComponents.count == 1 || pathComponents.count == 3,
              components.path == "/" + pathComponents.joined(separator: "/"),
              let workspaceID = try? WorkspaceID(uuidString: String(pathComponents[0])),
              let queryItems = components.queryItems,
              queryItems.count == 1,
              queryItems[0].name == "url",
              let payload = queryItems[0].value,
              let data = Data(base64Encoded: paddedBase64(payload)),
              let urlString = String(data: data, encoding: .utf8),
              let url = URL(string: urlString),
              isWebURL(url) else {
            return nil
        }
        let tabID = pathComponents.count == 3 ? try? TabID(uuidString: String(pathComponents[1])) : nil
        let paneID = pathComponents.count == 3 ? try? PaneID(uuidString: String(pathComponents[2])) : nil
        guard pathComponents.count == 1 || (tabID != nil && paneID != nil) else { return nil }
        return BrowserDestination(workspaceID: workspaceID, tabID: tabID, paneID: paneID, url: url)
    }

    private static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else {
            return false
        }
        return true
    }

    private static func paddedBase64(_ payload: String) -> String {
        let base64 = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        guard remainder != 0 else { return base64 }
        return base64 + String(repeating: "=", count: 4 - remainder)
    }
}
