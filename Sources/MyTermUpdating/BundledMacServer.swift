import Darwin
import Foundation
import MyTermContinuity
import MyTermCore

/// Selects signed generations for the server that owns this desktop profile’s workspaces.
public struct BundledMacServer: Sendable {
    public let location: LocalRustWorkspaceServerLocation
    private let preferencesDomain: String

    public init(namespace: URL, preferencesDomain: String = MacServerProvenance.appIdentifier) {
        location = .init(namespace: namespace, appIdentifier: MacServerProvenance.appIdentifier)
        self.preferencesDomain = preferencesDomain
    }

    private var selection: URL { location.activationDirectory.appendingPathComponent("selected.json") }
    private var restartJournal: URL { location.activationDirectory.appendingPathComponent("restart.json") }

    private func paths() throws -> MacServerManager.Paths {
        let owner = try MacServerManager.Owner(name: nil)
        return .init(instance: "Local", owner: owner, managed: false, root: location.activationDirectory,
                     runtime: location.runtime, label: location.label, bundledNamespace: location.namespace)
    }

    private func activation(_ paths: MacServerManager.Paths, forRestart: Bool = false,
                            restarting: Bool = false) -> MacServerActivation {
        let supervisor = MacServerSupervisor(paths, launchctl: MacServerSupervisor.systemLaunchctl)
        let journal = forRestart ? restartJournal : paths.activationJournal
        return .init(file: journal, uid: paths.owner.uid,
                     runtime: supervisor.activationRuntime(startup: .manual, enabled: false, restarting: restarting),
                     verify: { generation in
                         if let manifest = generation.manifest {
                             let directory = paths.payload(manifest, generationLayout: true)
                             let server = generation.executable
                             let manager = directory.appendingPathComponent(MacServerProvenance.managerName)
                             guard MacServerProvenance.isServer(server, in: directory) else {
                                 throw MacServerError("The local server update path does not match its verified generation.")
                             }
                             try MacServerFiles.directory(paths.payloads, owner: paths.owner.uid, group: paths.owner.gid, create: false)
                             try MacServerFiles.directory(directory, owner: paths.owner.uid, group: paths.owner.gid, create: false)
                             try MacServerFiles.payload(server, owner: paths.owner.uid, mode: 0o700)
                             try MacServerFiles.payload(manager, owner: paths.owner.uid, mode: 0o700)
                             try MacServerProvenance.verifyInstalledServer(server, manifest: manifest)
                             try MacServerProvenance.verifyInstalledManager(manager, manifest: manifest)
                         } else {
                             guard supervisor.isLegacyBundledTool(generation.executable) else {
                                 throw MacServerError("The previous local server path is outside this workspace profile.")
                             }
                             try MacServerProvenance.verifyExecutable(generation.executable, identifier: MacServerProvenance.serverIdentifier)
                         }
                     }, commit: { generation in
                         guard !forRestart else { return }
                         try MacServerFiles.write(JSONEncoder().encode(generation), to: selection, mode: 0o600)
                     })
    }

    private func recoverRestart(_ paths: MacServerManager.Paths, allowingUpdateRepair: Bool = false) throws -> MacServerActivation.Record? {
        let transaction = activation(paths, forRestart: true)
        guard let current = try transaction.read(), current.phase == .switching || current.phase == .repair else { return nil }
        let recovered = try transaction.recover()
        if recovered?.phase == .repair, !allowingUpdateRepair {
            throw MacServerError("The local server couldn’t recover after restarting. Try restarting again or check for a server update.")
        }
        return recovered
    }

    /// An update keeps the session owner, and every shell inherits what that was started with.
    static let restartAdvice = " Some fixes reach terminals only after Servers > Local Server > Restart Server."

    /// How the app restarts a session owner that cannot restart itself.
    public var legacyOwner: any LegacyOwnerRestarting {
        let socket = (try? paths().publicSocket) ?? location.runtime.appendingPathComponent("terminal.sock")
        return BundledLegacyOwner(
            observe: { try activeOwner() },
            prepare: { try verifiedRetirementExecutable() },
            publicSocket: socket,
            run: { executable, arguments in try ApplicationUpdate.run(executable.path, arguments, timeout: 15) })
    }

    /// The live session owner, if one is running.
    func activeOwner() throws -> LegacyOwner? {
        let paths = try paths()
        let live = try activation(paths, forRestart: true, restarting: true).runtime.observe()
        guard let owner = live.owner, let pid = UInt32(exactly: owner.pid) else { return nil }
        return LegacyOwner(pid: pid, startSeconds: owner.startSeconds)
    }

    /// The selected release goes through the same verification a normal start uses before anything
    /// of it runs, and must say it can retire an owner.
    func verifiedRetirementExecutable() throws -> URL {
        guard let generation = try selected() else {
            throw MacServerError("No verified server release is selected to retire the old session owner.")
        }
        let paths = try paths()
        try activation(paths).verify(generation)
        let capabilities: String
        do { capabilities = try MacServerSupervisor.ownerRetireCapabilities(of: generation.executable, managedOwner: nil) }
        catch { throw MacServerError(BundledLegacyOwner.unsupportedRelease) }
        try BundledLegacyOwner.requireRetireCapability(in: capabilities)
        return generation.executable
    }

    private func selected() throws -> MacServerActivation.Generation? {
        guard try MacServerFiles.exists(selection) else { return nil }
        let info = try MacServerFiles.check(selection, owner: getuid(), type: S_IFREG, forbidden: 0o077)
        guard info.st_size <= 8192,
              let generation = try? JSONDecoder().decode(MacServerActivation.Generation.self, from: Data(contentsOf: selection)) else {
            throw MacServerError("The local server selection needs repair. Check for a compatible verified update.")
        }
        return generation
    }

    /// Called while holding the frontend registration lock. A pending journal owns recovery.
    public func activeExecutable() throws -> URL? {
        preparePermissionIdentity()
        let paths = try paths()
        let restart = try recoverRestart(paths)
        let updater = activation(paths)
        if let journal = try updater.recover(), journal.phase == .repair {
            throw MacServerError(journal.message)
        }
        let live = try restart.map { _ in try updater.runtime.observe() }
        let restarted = restart.flatMap { record in
            record.owner == live?.owner && record.previous.matches(live?.frontend) ? record.previous : nil
        }
        guard let generation = try restarted ?? selected() else { return seedBaseline(paths, updater: updater) }
        try updater.verify(generation)
        return generation.executable
    }

    /// With nothing selected, a cold start would run the app's bare executable and ask macOS for
    /// permissions as a hashed path. Stage and select the app's own verified release first so the
    /// first server ever started already runs from the signed server bundle.
    ///
    /// Only a start with no server running qualifies: a live legacy server is replaced through the
    /// update flow, which keeps its session owner. A failure falls back to the bundled executable,
    /// because a terminal that starts without the stable identity beats one that does not start.
    private func seedBaseline(_ paths: MacServerManager.Paths, updater: MacServerActivation) -> URL? {
        let app = Bundle.main.bundleURL
        do {
            guard try MacServerProvenance.readManifest(app).serverBundleSHA256 != nil else { return nil }
            let live = try updater.runtime.observe()
            guard live.frontend == nil, live.owner == nil else { return nil }
            try SessionHostSocket.prepareDirectory(location.namespace)
            try SessionHostSocket.prepareDirectory(paths.root)
            let lock = try MacServerFiles.lock(paths.root.appendingPathComponent("payload.lock"), owner: paths.owner.uid)
            defer { close(lock) }
            let payload = try MacServerProvenance.stageVerifiedPayload(from: app, into: paths.payloads)
            let next = MacServerActivation.Generation(executable: payload.executable, manifest: payload.manifest)
            try updater.verify(next)
            try MacServerSupervisor.requireSessionOwner(next.executable, managedOwner: nil)
            try updater.commit(next)
            return next.executable
        } catch {
            MacServerProvenance.logCleanup("select the bundled server release for a cold start", path: app, error: error)
            return nil
        }
    }

    /// Recover on desktop startup even when no release check is due.
    public func recover() throws -> String? {
        try recover(preparingPermissionIdentity: preparePermissionIdentity)
    }

    func recover(preparingPermissionIdentity: () -> Void) throws -> String? {
        // A live frontend can satisfy every connection without running startup preparation.
        preparingPermissionIdentity()
        let paths = try paths()
        let transaction = activation(paths)
        let current = try transaction.read()
        let restart = try activation(paths, forRestart: true).read()
        guard current?.phase == .switching || current?.phase == .repair
                || restart?.phase == .switching || restart?.phase == .repair else {
            guard let current else { return nil }
            // Only while the owner this update kept is still the one running.
            let keepsOwner = current.phase == .activated && current.owner != nil
                && (try? transaction.runtime.observe().owner) == current.owner
            return current.message + (keepsOwner ? Self.restartAdvice : "")
        }
        let lock = try location.reserveFrontendRegistration(waiting: 5)
        defer { close(lock) }
        let recoveredRestart = try recoverRestart(paths)
        let record = try transaction.recover()
        if let record, record.phase == .repair { throw MacServerError(record.message) }
        if recoveredRestart?.phase == .activated || recoveredRestart?.phase == .restored {
            return "Local server recovered. Terminal sessions reconnect automatically."
        }
        return record?.message
    }

    public func restartFrontend() throws -> String {
        preparePermissionIdentity()
        let lock = try location.reserveFrontendRegistration(waiting: 5)
        defer { close(lock) }
        let paths = try paths()
        let recovered = try recoverRestart(paths)
        let history = try activation(paths).recover()
        if let history, history.phase == .repair { throw MacServerError(history.message) }

        let updater = activation(paths, forRestart: true, restarting: true)
        let live = try updater.runtime.observe()
        guard let owner = live.owner else {
            throw MacServerError("Open a terminal to start the local server before restarting it.")
        }
        let selection = try selected()
        let generation: MacServerActivation.Generation
        if let executable = live.frontend {
            let known = [selection, history?.candidate, history?.previous].compactMap { $0 }
            generation = known.first { $0.matches(executable) } ?? .init(executable: executable, manifest: nil)
        } else if let selection {
            generation = selection
        } else {
            throw MacServerError("The verified frontend to restart could not be identified.")
        }
        if recovered?.owner == owner, recovered?.previous == generation {
            return "Local server recovered. Terminal sessions reconnect automatically."
        }
        try SessionHostSocket.prepareDirectory(location.namespace)
        try SessionHostSocket.prepareDirectory(paths.root)
        try updater.restartFrontend(generation, owner: owner)
        return "Local server restarted. Terminal sessions reconnect automatically."
    }

    private func preparePermissionIdentity() {
        MacServerProvenance.preparePermissionIdentity(from: Bundle.main.bundleURL, managed: false)
    }

    /// The acquisition path supplies an app, and this entry point always verifies the sealed
    /// release and both immutable executables. It is also used by the signed manager CLI.
    public func update(from sourceApp: URL, current: MacServerProvenance.Manifest?,
                       expectedVersion: AppVersion? = nil, channel: UpdateCheck.Channel,
                       automatic: Bool) throws -> String {
        let paths = try paths()
        try SessionHostSocket.prepareDirectory(location.namespace)
        try SessionHostSocket.prepareDirectory(paths.root)
        let updater = activation(paths)
        let supervisor = MacServerSupervisor(paths, launchctl: MacServerSupervisor.systemLaunchctl)
        let payloadLock = try MacServerFiles.lock(paths.root.appendingPathComponent("payload.lock"), owner: paths.owner.uid)
        defer { close(payloadLock) }
        func stage(authorizeRepair: (() throws -> Void)? = nil) throws -> MacServerProvenance.Payload {
            try MacServerProvenance.stage(
                from: sourceApp, into: paths.payloads, fileMode: 0o700,
                verifyApp: { app in
                    let manifest = try MacServerProvenance.verifyDistributionApp(app)
                    guard manifest.channel == channel, expectedVersion == nil || expectedVersion == AppVersion(manifest.version) else {
                        throw MacServerError("The verified server release does not match the selected version or channel.")
                    }
                    return manifest
                }, verifyServer: MacServerProvenance.verifyInstalledServer,
                verifyManager: { try MacServerProvenance.verifyExecutable($0, identifier: MacServerProvenance.managerIdentifier) },
                authorizeRepair: authorizeRepair)
        }
        let staged = Result { try stage() }
        let lock = try location.reserveFrontendRegistration(waiting: 5)
        defer { close(lock) }
        let restart = try recoverRestart(paths, allowingUpdateRepair: true)
        let candidate: MacServerProvenance.Payload
        if case .failure = staged, !automatic {
            candidate = try stage {
                let live = try updater.runtime.observe()
                guard live.frontend == nil, live.owner == nil else {
                    throw MacServerError("The damaged payload could still belong to a live server. Keep the session owner running.")
                }
            }
        } else {
            candidate = try staged.get()
        }
        let history = try updater.recover()
        let updateRepair = history.flatMap { $0.phase == .repair ? $0 : nil }
        let restartRepair = restart.flatMap { $0.phase == .repair ? $0 : nil }
        let repair = updateRepair ?? restartRepair
        let live = try updater.runtime.observe()
        let initial: MacServerActivation.Generation?
        do {
            initial = try selected()
        } catch {
            if automatic { throw error }
            initial = nil
        }
        let journalServing: MacServerActivation.Generation?
        if initial == nil, let history, let frontend = live.frontend {
            let generations = history.phase == .activated ? [history.candidate, history.previous] : [history.previous, history.candidate]
            journalServing = generations.first { $0.matches(frontend) }
            if let journalServing { try updater.verify(journalServing) }
        } else {
            journalServing = nil
        }
        let preferences = UserDefaults.standard.persistentDomain(forName: preferencesDomain)
        let automaticAllowed = preferences?["updates.automaticChecks"] as? Bool ?? true
        let pin = preferences?["updates.serverPinnedVersion"] as? String
        if automatic, history?.failedCandidate == candidate.manifest {
            throw MacServerActivationRejection("This verified release needs a manual retry after a previous server update failed.")
        }
        guard let baseline = initial?.manifest ?? journalServing?.manifest ?? current ?? (live.frontend == nil && live.owner == nil ? candidate.manifest : nil) else {
            throw MacServerError("The running local server’s release channel could not be verified. Use the desktop updater or explicitly select a compatible release.")
        }
        try MacServerActivation.checkPolicy(current: baseline, candidate: candidate.manifest,
            automatic: automatic, automaticAllowed: automaticAllowed, pin: pin,
            explicitChannel: automatic ? nil : channel)
        let next = MacServerActivation.Generation(executable: candidate.executable, manifest: candidate.manifest)
        if repair == nil, next.manifest == initial?.manifest, next.matches(initial?.executable),
           live.frontend == nil || next.matches(live.frontend) {
            return "Local server \(candidate.manifest.version) is ready."
        }
        func pruneAfterSelection() {
            do {
                guard let selected = try selected() else { return }
                let history = try updater.read()
                try supervisor.prunePayloads(retaining: [selected] + (history.map { [$0.previous, $0.candidate] } ?? []),
                                             startup: .manual)
            } catch {
                MacServerProvenance.logCleanup("inspect obsolete local server payloads", path: paths.payloads, error: error)
            }
        }
        // A release with a server bundle still replaces a legacy frontend: only the bundle
        // gives macOS a stable identity to attribute privacy grants to.
        if initial == nil, repair == nil, current == candidate.manifest, candidate.manifest.serverBundleSHA256 == nil,
           let frontend = live.frontend, supervisor.isLegacyBundledTool(frontend),
           try ApplicationUpdate.digest(frontend) == candidate.manifest.serverSHA256 {
            try updater.verify(next)
            try updater.commit(next)
            pruneAfterSelection()
            return "Local server \(candidate.manifest.version) is ready."
        }
        if let repair {
            try updater.repair(next, using: repair, adoptingJournal: updateRepair == nil ? restartJournal : nil)
            pruneAfterSelection()
            return "Local server \(candidate.manifest.version) activated. Terminal sessions reconnect automatically."
        }
        if let owner = live.owner {
            let serving = live.frontend.flatMap { executable -> MacServerActivation.Generation? in
                if initial?.matches(executable) == true { return initial }
                if let journalServing { return journalServing }
                if supervisor.isLegacyBundledTool(executable) { return .init(executable: executable, manifest: nil) }
                return nil
            }
            guard let previous = serving ?? (live.frontend == nil ? initial : nil) else {
                throw MacServerError("The previous frontend could not be identified. Keep the session owner running and check the server status.")
            }
            do {
                _ = try updater.activate(next, replacing: previous, owner: owner)
            } catch {
                if try updater.read()?.failedCandidate == candidate.manifest {
                    throw MacServerActivationRejection(error.localizedDescription)
                }
                throw error
            }
            pruneAfterSelection()
            return "Local server \(candidate.manifest.version) activated. Terminal sessions reconnect automatically."
                + Self.restartAdvice
        }
        guard live.frontend == nil else {
            throw MacServerError("Legacy terminal sessions stay on their current server. Retry after those sessions finish.")
        }
        try updater.verify(next)
        try MacServerSupervisor.requireSessionOwner(next.executable, managedOwner: nil)
        try supervisor.removeInactiveFrontend(startup: .manual, enabled: false)
        try updater.commit(next)
        pruneAfterSelection()
        return "Local server \(candidate.manifest.version) is verified and ready for new sessions."
    }

    public func synchronizeInstalled(_ app: URL, current: MacServerProvenance.Manifest) throws -> String? {
        if let selected = try selected()?.manifest {
            guard selected.channel == current.channel,
                  let installedVersion = AppVersion(current.version), let selectedVersion = AppVersion(selected.version),
                  installedVersion > selectedVersion || installedVersion == selectedVersion
                    && (UInt64(current.build) ?? 0) > (UInt64(selected.build) ?? 0)
                    // The same release gaining its server bundle still has to switch the frontend.
                    || current.addsServerBundle(to: selected) else { return nil }
            return try update(from: app, current: selected, channel: current.channel, automatic: true)
        }
        // Record a verified baseline for future cask upgrades. An older untracked live
        // executable can only establish that baseline when it matches this sealed bundle.
        let updater = try activation(paths())
        let live = try updater.runtime.observe()
        if let frontend = live.frontend {
            guard try ApplicationUpdate.digest(frontend) == current.serverDigest(for: frontend) else { return nil }
        } else if live.owner != nil {
            return nil
        }
        return try update(from: app, current: current, channel: current.channel, automatic: true)
    }

    public func update(release: AppRelease, current: MacServerProvenance.Manifest,
                       automatic: Bool) async throws -> String {
        try await MacServerProvenance.withVerifiedReleaseApp(release) { app in
            try update(from: app, current: current, expectedVersion: release.version,
                       channel: release.channel, automatic: automatic)
        }
    }
}
