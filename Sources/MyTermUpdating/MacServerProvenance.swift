import CryptoKit
import CoreServices
import Darwin
import Foundation
import MyTermContinuity
import MyTermCore
import OSLog
import Security

/// Contents/Resources/MyTermServerManifest.json is sealed by the Developer ID app signature.
/// Read it only after Apple validates the containing bundle, then verify the copied payload too.
public enum MacServerProvenance {
    public static let serverName = LocalRustWorkspaceServerLocation.executableName
    public static let managerName = "MyTermServerManager"
    public static let appIdentifier = "com.gordonbeeming.myterm"
    public static let serverIdentifier = appIdentifier + ".local-terminal"
    public static let managerIdentifier = appIdentifier + ".server-manager"
    /// Directory name of the bundle whose executable is the server. macOS keys privacy grants for
    /// code inside an app bundle on the bundle identifier, which survives every server update;
    /// a bare executable is keyed on its path, which changes with each release.
    public static let serverBundleName = "MyTerm Server.app"

    public struct Manifest: Codable, Equatable, Sendable {
        public let schema: Int
        public let version: String
        public let build: String
        public let channel: UpdateCheck.Channel
        public let serverSHA256: String
        public let managerSHA256: String
        /// Digest of the executable inside the release's `MyTerm Server.app`. Releases that ship the
        /// bundle launch the server from it so macOS attributes privacy grants to a stable identity.
        public let serverBundleSHA256: String?

        var directoryName: String {
            SHA256.hash(data: Data((serverSHA256 + managerSHA256).utf8))
                .map { String(format: "%02x", $0) }.joined()
        }

        public init(schema: Int, version: String, build: String, channel: UpdateCheck.Channel,
                    serverSHA256: String, managerSHA256: String, serverBundleSHA256: String? = nil) {
            self.schema = schema
            self.version = version
            self.build = build
            self.channel = channel
            self.serverSHA256 = serverSHA256
            self.managerSHA256 = managerSHA256
            self.serverBundleSHA256 = serverBundleSHA256
        }

        /// True when this manifest is `current` plus the server bundle: an updater that predates
        /// the bundle drops the field from its receipt, so the same release reads back without it.
        func addsServerBundle(to current: Manifest) -> Bool {
            serverBundleSHA256 != nil && current.serverBundleSHA256 == nil
                && Manifest(schema: schema, version: version, build: build, channel: channel,
                            serverSHA256: serverSHA256, managerSHA256: managerSHA256) == current
        }

        /// The digest the server at `executable` must have: the bundle's executable for the bundle
        /// layout and the standalone one for the original layout.
        func serverDigest(for executable: URL) -> String {
            MacServerProvenance.isBundledServer(executable) ? (serverBundleSHA256 ?? "") : serverSHA256
        }
    }

    public static func verifyDistributionApp(_ app: URL) throws -> Manifest {
        var arm64: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard #available(macOS 26.0, *), sysctlbyname("hw.optional.arm64", &arm64, &size, nil, 0) == 0, arm64 == 1 else {
            throw MacServerError("Standalone MyTerm server releases require Apple silicon and macOS 26 or later.")
        }
        try ApplicationUpdate.verifySignature(app, identifier: appIdentifier)
        try ApplicationUpdate.assessNotarized(app, diskImage: false)
        let manifest = try readManifest(app)
        try verifyInstalledServer(bundledServer(in: app), manifest: manifest)
        if manifest.serverBundleSHA256 != nil {
            try verifyInstalledServer(bundledServerBundleExecutable(in: app), manifest: manifest)
        }
        try verifyInstalledManager(executable(managerName, in: app), manifest: manifest)
        return manifest
    }

    public static func verifyDistributionImage(_ dmg: URL, sha256: String) throws {
        guard sha256 == (try ApplicationUpdate.digest(dmg)) else {
            throw MacServerError("The server download failed its SHA-256 check. Download it again from the release.")
        }
        try ApplicationUpdate.verifySignature(dmg, identifier: appIdentifier + ".dmg", deep: false)
        try ApplicationUpdate.assessNotarized(dmg, diskImage: true)
    }

    static func withVerifiedReleaseApp<T: Sendable>(
        _ release: AppRelease, use: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        guard let asset = release.asset else {
            throw MacServerError("The release has no verified download yet. Check again when it is published.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("myterm-server-update-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let mount = directory.appendingPathComponent("volume")
        defer {
            do {
                // An unsuccessful detach can leave the image mounted below this directory.
                // rmdir verifies it is unmounted and empty before removing the download.
                if try MacServerFiles.exists(mount), rmdir(mount.path) != 0 {
                    throw MacServerFiles.system("remove the server update mountpoint")
                }
                try FileManager.default.removeItem(at: directory)
            } catch {
                logCleanup("remove the downloaded server update", path: directory, error: error)
            }
        }
        let dmg = directory.appendingPathComponent("update.dmg")
        try await ReleaseDownload(url: asset.url, destination: dmg).download()
        try Task.checkCancellation()
        return try await Task.detached {
            try verifyDistributionImage(dmg, sha256: asset.sha256)
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
            try ApplicationUpdate.run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, dmg.path])
            defer {
                do { try ApplicationUpdate.run("/usr/bin/hdiutil", ["detach", mount.path], timeout: 15) }
                catch { logCleanup("detach the server update image", path: mount, error: error) }
            }
            let app = mount.appendingPathComponent("myterm.app")
            let manifest = try verifyDistributionApp(app)
            guard AppVersion(manifest.version) == release.version, manifest.channel == release.channel else {
                throw MacServerError("The signed server release does not match the version and channel in the update feed.")
            }
            return try use(app)
        }.value
    }

    static func logCleanup(_ operation: String, path: URL, error: Error) {
        Logger(subsystem: appIdentifier, category: "server-updates")
            .error("Could not \(operation, privacy: .public). \(path.path, privacy: .private) \(error.localizedDescription, privacy: .private)")
    }

    public struct Payload {
        public let manifest: Manifest
        public let executable: URL
        public let manager: URL
    }

    /// Stage verified bytes at an immutable launch path. The caller owns activation and
    /// must retain previous payload directories while any frontend or session owner uses them.
    public static func stageVerifiedPayload(from app: URL, into payloads: URL) throws -> Payload {
        try stage(from: app, into: payloads, fileMode: 0o700,
                  verifyApp: verifyDistributionApp, verifyServer: verifyInstalledServer,
                  verifyManager: { try verifyExecutable($0, identifier: managerIdentifier) })
    }

    static func stage(from app: URL, into payloads: URL, fileMode: mode_t,
                      verifyApp: (URL) throws -> Manifest, verifyServer: (URL, Manifest) throws -> Void,
                      verifyManager: (URL) throws -> Void,
                      authorizeRepair: (() throws -> Void)? = nil, legacyLayout: Bool = false,
                      managed: Bool = false) throws -> Payload {
        let files = FileManager.default
        let owner = geteuid()
        let group = owner == 0 ? 0 : getegid()
        try MacServerFiles.directory(payloads, owner: owner, group: group, mode: fileMode)
        let stage = payloads.appendingPathComponent(".install-\(UUID().uuidString)")
        try MacServerFiles.directory(stage, owner: owner, group: group)
        defer {
            do { try files.removeItem(at: stage) }
            catch { logCleanup("remove the staged server update snapshot", path: stage, error: error) }
        }
        let snapshot = stage.appendingPathComponent("myterm.app")
        // An app swap cannot change the copy while the installer verifies the sealed resources.
        try ApplicationUpdate.run("/usr/bin/ditto", [app.path, snapshot.path])
        let manifest = try verifyApp(snapshot)
        let destination = payloads.appendingPathComponent(legacyLayout ? manifest.serverSHA256 : manifest.directoryName)
        try MacServerFiles.directory(destination, owner: owner, group: group, mode: fileMode)
        let sourceServer = try bundledServer(in: snapshot)
        // A release that ships the server bundle runs from it. Releases that predate the bundle
        // keep their standalone executable, which an older updater may still have selected.
        let bundled = manifest.serverBundleSHA256 != nil
        let selected = try installedServer(in: destination)
        let server: URL
        if bundled {
            server = serverInBundle(payload: destination)
        } else {
            server = try MacServerFiles.exists(selected) ? selected : destination.appendingPathComponent(sourceServer.lastPathComponent)
        }
        // A bundle payload also keeps the standalone executable. A manager from an older release
        // that launchd still has loaded resolves the server by that name when its owner restarts,
        // and would otherwise find nothing to run.
        let standalone = bundled ? destination.appendingPathComponent(sourceServer.lastPathComponent) : server
        let manager = destination.appendingPathComponent(managerName)
        if bundled {
            try stageServerBundle(from: bundledServerBundle(in: snapshot), into: destination, stage: stage,
                                  manifest: manifest, owner: owner, group: group, fileMode: fileMode,
                                  verifyServer: verifyServer, authorizeRepair: authorizeRepair)
            try writeServerBundleRecord(in: destination, manifest: manifest, mode: fileMode)
        }
        for target in [standalone, manager] {
            func verify(_ file: URL) throws {
                try MacServerFiles.payload(file, owner: owner, mode: fileMode)
                if target == standalone {
                    try checkDigest(file, manifest: manifest)
                    try verifyServer(file, manifest)
                } else {
                    try checkManagerDigest(file, manifest: manifest)
                    try verifyManager(file)
                }
            }
            var replace = false
            if try MacServerFiles.exists(target) {
                do {
                    try verify(target)
                    continue
                } catch {
                    guard let authorizeRepair else { throw error }
                    try authorizeRepair()
                    replace = true
                }
            }
            let candidate = stage.appendingPathComponent(target.lastPathComponent)
            let source = target == standalone ? sourceServer : executable(managerName, in: snapshot)
            try MacServerFiles.copyExecutable(from: source,
                                              to: candidate, mode: fileMode)
            try verify(candidate)
            let options: UInt32 = replace ? 0 : UInt32(RENAME_EXCL)
            if renamex_np(candidate.path, target.path, options) != 0 {
                guard !replace, errno == EEXIST else { throw MacServerFiles.system("publish the verified payload") }
                try verify(target)
            }
        }
        try MacServerFiles.syncDirectory(destination)
        try MacServerFiles.syncDirectory(payloads)
        preparePermissionIdentity(from: snapshot, managed: managed)
        return Payload(manifest: manifest, executable: server, manager: manager)
    }

    /// Copy the signed server bundle as one unit: its signature seals the Info.plist and resources
    /// next to the executable, so the executable alone would no longer verify.
    private static func stageServerBundle(
        from source: URL, into destination: URL, stage: URL, manifest: Manifest, owner: uid_t, group: gid_t,
        fileMode: mode_t, verifyServer: (URL, Manifest) throws -> Void, authorizeRepair: (() throws -> Void)?
    ) throws {
        let bundle = destination.appendingPathComponent(serverBundleName, isDirectory: true)
        func verify(_ executable: URL) throws {
            try MacServerFiles.payload(executable, owner: owner, mode: fileMode)
            try checkDigest(executable, manifest: manifest)
            try verifyServer(executable, manifest)
        }
        var replace = false
        if try MacServerFiles.exists(bundle) {
            do {
                try verify(serverInBundle(payload: destination))
                return
            } catch {
                guard let authorizeRepair else { throw error }
                try authorizeRepair()
                replace = true
            }
        }
        guard try MacServerFiles.exists(source) else {
            throw MacServerError("The release declares a server bundle that it does not contain.")
        }
        let candidate = stage.appendingPathComponent(serverBundleName, isDirectory: true)
        try MacServerFiles.copyBundle(from: source, to: candidate, owner: owner, group: group, mode: fileMode)
        try verify(serverInBundle(payload: stage))
        // A directory can only replace another by exchange, and the stage cleanup then removes the old one.
        let options: UInt32 = replace ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        if renamex_np(candidate.path, bundle.path, options) != 0 {
            guard !replace, errno == EEXIST else { throw MacServerFiles.system("publish the verified server bundle") }
            try verify(serverInBundle(payload: destination))
        }
    }

    static func preparePermissionIdentity(from app: URL, managed: Bool) {
        let source = app.appendingPathComponent(MacServerPermissionIdentity.bundledPath, isDirectory: true)
        let directory = MacServerPermissionIdentity.installationDirectory(managed: managed)
        let installed = MacServerPermissionIdentity.bundle(in: directory)
        do {
            guard try MacServerFiles.exists(source) else { return }
            let exists = try MacServerFiles.exists(installed)
            let uid = geteuid()
            let gid = uid == 0 ? 0 : getegid()
            try MacServerFiles.directory(directory, owner: uid, group: gid,
                                         mode: managed ? 0o755 : 0o700, create: !exists)
            if exists {
                guard MacServerPermissionIdentity.isTrustedBundle(installed) else {
                    throw MacServerError("The installed MyTerm permission identity could not be verified.")
                }
            } else {
                // Older releases can still roll back. Keep any already installed identity
                // at the same path and let macOS retain the user's own decision.
                guard MacServerPermissionIdentity.isTrustedBundle(source) else {
                    throw MacServerError("The bundled MyTerm permission identity could not be verified.")
                }
                let staging = directory.appendingPathComponent(".install-\(UUID())", isDirectory: true)
                try MacServerFiles.directory(staging, owner: uid, group: gid)
                defer {
                    do { try FileManager.default.removeItem(at: staging) }
                    catch { logCleanup("remove the staged permission identity", path: staging, error: error) }
                }
                let candidate = MacServerPermissionIdentity.bundle(in: staging)
                try ApplicationUpdate.run("/usr/bin/ditto", ["--noextattr", "--noacl", source.path, candidate.path])
                guard MacServerPermissionIdentity.isTrustedBundle(candidate) else {
                    throw MacServerError("The copied MyTerm permission identity could not be verified.")
                }
                if renamex_np(candidate.path, installed.path, UInt32(RENAME_EXCL)) != 0 {
                    guard errno == EEXIST, MacServerPermissionIdentity.isTrustedBundle(installed) else {
                        throw MacServerFiles.system("install the signed MyTerm permission identity")
                    }
                }
                try MacServerFiles.syncDirectory(directory)
            }
            let status = LSRegisterURL(installed as CFURL, false)
            guard status == noErr else {
                throw MacServerError("Could not register the MyTerm permission identity with LaunchServices (\(status)).")
            }
        } catch {
            // The OS still decides grants. An unavailable identity must not prevent
            // a server from starting or interfere with a verified session handoff.
            logCleanup("prepare the server permission identity", path: installed, error: error)
        }
    }

    public static func executable(_ name: String, in app: URL) -> URL {
        app.appendingPathComponent("Contents/MacOS").appendingPathComponent(name)
    }

    static func bundledServer(in app: URL) throws -> URL {
        try installedServer(in: app.appendingPathComponent("Contents/MacOS"))
    }

    /// The server bundle a release ships beside its helpers.
    static func bundledServerBundle(in app: URL) -> URL {
        app.appendingPathComponent("Contents/Helpers").appendingPathComponent(serverBundleName, isDirectory: true)
    }

    static func bundledServerBundleExecutable(in app: URL) -> URL {
        bundledServerBundle(in: app).appendingPathComponent("Contents/MacOS").appendingPathComponent(serverName)
    }

    /// Where the server runs from inside one installed payload directory.
    static func serverInBundle(payload: URL) -> URL {
        payload.appendingPathComponent(serverBundleName, isDirectory: true)
            .appendingPathComponent("Contents/MacOS").appendingPathComponent(serverName)
    }

    /// True for `<payload>/MyTerm Server.app/Contents/MacOS/<server>`.
    static func isBundledServer(_ url: URL) -> Bool {
        let macOS = url.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        return LocalRustWorkspaceServerLocation.isServerExecutableName(url.lastPathComponent)
            && macOS.lastPathComponent == "MacOS" && contents.lastPathComponent == "Contents"
            && contents.deletingLastPathComponent().lastPathComponent == serverBundleName
    }

    /// The payload directory holding a server or manager, whichever layout it uses.
    static func payloadDirectory(of tool: URL) -> URL {
        isBundledServer(tool)
            ? tool.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            : tool.deletingLastPathComponent()
    }

    /// The manager always sits in the payload directory, beside the server or its bundle.
    static func manager(beside server: URL) -> URL {
        payloadDirectory(of: server).appendingPathComponent(managerName)
    }

    /// The server a payload directory runs. Pass the manifest the payload was selected under: a
    /// receipt written by an updater that predates the bundle names the standalone executable
    /// even after a later release adds the bundle to the same directory.
    static func installedServer(in directory: URL, manifest: Manifest? = nil) throws -> URL {
        let bundled = serverInBundle(payload: directory)
        // A receipt that names the bundle requires it. Falling back to the standalone copy would
        // run a server nobody selected, so a missing bundle fails verification instead.
        if manifest?.serverBundleSHA256 != nil { return bundled }
        if manifest == nil, try MacServerFiles.exists(bundled) { return bundled }
        let current = directory.appendingPathComponent(serverName)
        if try MacServerFiles.exists(current) { return current }
        let previous = directory.appendingPathComponent(LocalRustWorkspaceServerLocation.previousExecutableName)
        return try MacServerFiles.exists(previous) ? previous : current
    }

    /// Names the digest of the bundled server beside it. A managed owner cannot read the private
    /// receipt, and the launchd definition has no room for a second digest, so this root-owned
    /// record in the payload directory is how it learns which bytes were activated.
    static let serverBundleRecordName = "server-bundle.json"

    private struct ServerBundleRecord: Codable {
        let sha256: String
    }

    static func writeServerBundleRecord(in payload: URL, manifest: Manifest, mode: mode_t) throws {
        guard let digest = manifest.serverBundleSHA256 else { return }
        let data = try JSONEncoder().encode(ServerBundleRecord(sha256: digest))
        try MacServerFiles.write(data, to: payload.appendingPathComponent(serverBundleRecordName), mode: mode & 0o644)
    }

    /// The digest the payload's server bundle must have, from a record owned by `owner`.
    static func serverBundleDigest(in payload: URL, owner: uid_t) throws -> String {
        let record = payload.appendingPathComponent(serverBundleRecordName)
        let info = try MacServerFiles.check(record, owner: owner, type: S_IFREG, forbidden: 0o133)
        if owner == 0 { try MacServerFiles.requireNoACL(record) }
        guard info.st_size <= 512,
              let decoded = try? JSONDecoder().decode(ServerBundleRecord.self, from: Data(contentsOf: record)),
              decoded.sha256.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            throw MacServerError("The server bundle record is missing or invalid. Run repair --action payload.")
        }
        return decoded.sha256
    }

    /// The standalone executable a bundle payload keeps for managers from older releases.
    static func standaloneServer(beside server: URL) throws -> URL? {
        guard isBundledServer(server) else { return nil }
        let payload = payloadDirectory(of: server)
        for name in [serverName, LocalRustWorkspaceServerLocation.previousExecutableName] {
            let candidate = payload.appendingPathComponent(name)
            if try MacServerFiles.exists(candidate) { return candidate }
        }
        return nil
    }

    /// The bundled server beside a standalone one. A payload whose release selected the bundle
    /// has its digest record, so a bundle that is gone is damage to report, never a reason to
    /// run the standalone copy.
    static func bundledCounterpart(of standalone: URL) throws -> URL? {
        guard !isBundledServer(standalone) else { return nil }
        let payload = payloadDirectory(of: standalone)
        let bundled = serverInBundle(payload: payload)
        let selected = try MacServerFiles.exists(bundled)
            || MacServerFiles.exists(payload.appendingPathComponent(serverBundleRecordName))
        return selected ? bundled : nil
    }

    static func isServer(_ executable: URL, in directory: URL) -> Bool {
        executable.isFileURL && (executable.host == nil || executable.host == "")
            && LocalRustWorkspaceServerLocation.isServerExecutableName(executable.lastPathComponent)
            && MacServerFiles.samePath(payloadDirectory(of: executable).path, directory.path)
    }

    public static func verifyInstalledServer(_ url: URL, manifest: Manifest) throws {
        try checkDigest(url, manifest: manifest)
        try verifyExecutable(url, identifier: serverIdentifier)
    }

    public static func verifyInstalledManager(_ url: URL, manifest: Manifest) throws {
        try checkManagerDigest(url, manifest: manifest)
        try verifyExecutable(url, identifier: managerIdentifier)
    }

    static func checkManagerDigest(_ url: URL, manifest: Manifest) throws {
        guard try ApplicationUpdate.digest(url) == manifest.managerSHA256 else {
            throw MacServerError("The server manager failed its SHA-256 check. Use a verified copy of the same release.")
        }
    }

    static func checkDigest(_ url: URL, manifest: Manifest) throws {
        guard try ApplicationUpdate.digest(url) == manifest.serverDigest(for: url) else {
            throw MacServerError("The server payload failed its SHA-256 check. Use a verified copy of the release.")
        }
    }

    static func verifyExecutable(_ executable: URL, identifier: String) throws {
        let file = executable.standardizedFileURL
        guard file.path == file.resolvingSymlinksInPath().path,
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              FileManager.default.isExecutableFile(atPath: file.path),
              try ApplicationUpdate.containsArm64(file) else {
            throw MacServerError("The release must contain a regular Apple silicon executable.")
        }
        try ApplicationUpdate.verifySignature(file, identifier: identifier)
        var code: SecStaticCode?
        var information: CFDictionary?
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let info = information as? [String: Any],
              let flags = info[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & SecCodeSignatureFlags.runtime.rawValue != 0 else {
            throw MacServerError("The native server tools must be signed with the hardened runtime.")
        }
    }

    public static func readManifest(_ app: URL) throws -> Manifest {
        let url = app.appendingPathComponent("Contents/Resources/MyTermServerManifest.json")
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let infoData = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard let data = try handle.read(upToCount: 4097), data.count <= 4096,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data),
              manifest.schema == 1, AppVersion(manifest.version) != nil,
              let build = UInt64(manifest.build), build > 0,
              let info = try PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any],
              manifest.version == (info["CFBundleShortVersionString"] as? String),
              manifest.build == (info["CFBundleVersion"] as? String),
              manifest.channel.rawValue == (info["MyTermReleaseChannel"] as? String),
              manifest.serverSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              manifest.managerSHA256.wholeMatch(of: /[0-9a-f]{64}/) != nil,
              manifest.serverBundleSHA256.map({ $0.wholeMatch(of: /[0-9a-f]{64}/) != nil }) ?? true else {
            throw MacServerError("The signed server manifest does not describe this release.")
        }
        return manifest
    }
}

struct MacServerError: LocalizedError {
    let description: String
    init(_ description: String) { self.description = description }
    var errorDescription: String? { description }
}
