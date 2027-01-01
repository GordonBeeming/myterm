import Foundation
import MyTermCore
import MyTermUpdating
import Observation
import OSLog

/// The time source for restart waits, so tests can drive them without real sleeps.
struct RestartClock: Sendable {
    var now: @MainActor @Sendable () -> ContinuousClock.Instant
    var sleep: @MainActor @Sendable (Duration) async throws -> Void

    static let continuous = RestartClock(
        now: { ContinuousClock.now },
        sleep: { try await Task.sleep(for: $0) }
    )
}

struct PendingSwitchBack: Equatable {
    let plan: ApplicationUpdatePlan
    let release: AppRelease
    let hidden: Int
    let message: String

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.plan.id == rhs.plan.id }
}

/// Checks GitHub for a newer release and works out how this copy should be upgraded.
///
/// Homebrew owns bundle replacement and its installation records; the app runs that upgrade
/// without a terminal and keeps its output available until the user restarts.
@MainActor
@Observable
final class UpdateController {
    enum Status: Equatable {
        case idle
        case checking
        case upToDate(AppVersion)
        case available(AppRelease)
        case failed(String)

        var release: AppRelease? {
            guard case .available(let release) = self else { return nil }
            return release
        }
    }

    /// How this copy of the app should be upgraded.
    enum UpgradeRoute: Equatable {
        /// Installed by Homebrew; the upgrade runs without a terminal.
        case homebrew(command: String)
        /// Anything else — a DMG drag, or a build from source. Send them to the release.
        case releasePage
        case native
    }

    enum Installation: Equatable {
        case ready
        case running
        case installed
        case failed(String)
    }

    typealias UpgradeRunner = @Sendable (String, @escaping @Sendable (Data) async -> Void) async throws -> Int32

    enum ServerActivationRequest: Sendable {
        case recover
        case restart
        case download(AppRelease, automatic: Bool)
        case installed(URL, AppRelease)
        case installedAtStartup(URL, automatic: Bool)
        case confirmedChannel(app: URL, previous: MacServerProvenance.Manifest?, channel: UpdateCheck.Channel)
    }

    typealias ServerActivationRunner = @MainActor (ServerActivationRequest) async throws -> String?
    private let serverActivation: ServerActivationRunner?
    private let serverRestarter: (any ServerRestarting)?
    private let legacyOwner: (any LegacyOwnerRestarting)?
    private let legacyRestartTimeout: Duration
    private let legacyQuietPeriod: Duration
    private let restartPollInterval: Duration
    private let restartReconnectTimeout: Duration
    private(set) var serverActivationInFlight = false
    var canManageLocalServer: Bool {
        serverActivation != nil && !serverActivationInFlight && installation != .running && !isPreparingRestart
    }

    /// Where a full server restart stands. The server owns the wait for busy agents, so this only
    /// mirrors what its status replies say.
    enum ServerRestartPhase: Equatable {
        case idle
        /// The person has not yet agreed to stop every shell.
        case confirming
        case requesting
        case waiting(busy: Int)
        case restarting
        /// The server is back and agents are still coming back.
        case resuming
    }

    private(set) var serverRestartPhase: ServerRestartPhase = .idle
    /// Set when the person cancels, so the status poll stops without waiting for another reply.
    private var serverRestartCancelled = false
    /// Once the server has said it is restarting, or has stopped answering, a later `none` comes
    /// from the new server, not from someone cancelling.
    private var serverRestartBegan = false
    /// The session owner that answered first, so a later answer from another one proves it restarted.
    private var serverRestartOwner: UInt32?
    /// Set once an answer, or a connection that dropped after a request, hides what the server did.
    /// It lets servers that report no owner pid still tell a finished restart from a withdrawn one.
    private var serverRestartLostConnection = false
    /// The server could not be reached on the last poll. The phase stays where the last answer put
    /// it, so Restart Now and Cancel remain available while the connection comes back.
    private(set) var serverRestartReconnecting = false
    /// An answer to Restart Now or Cancel that already decides the attempt, for the poll to report.
    private var serverRestartConcluded: ServerRestartOutcome?
    /// A Restart Now or Cancel is waiting for its answer. A second action is ignored meanwhile, so
    /// Cancel cannot overtake a slower Restart Now.
    private(set) var serverRestartActionInFlight = false
    /// Why the last Restart Now or Cancel failed, shown beside the wait it did not change. Kept apart
    /// from the status line, which the waiting view does not show.
    private(set) var serverRestartActionError: String?
    /// How many agents are working or waiting for input, from the app's own state. A server that
    /// predates restart requests cannot report this, so its restart waits on the app's count.
    var agentBlockingCount: @MainActor () -> Int = { 0 }
    /// When something last started to hold the restart up: an agent becoming busy, or a pane starting
    /// to connect. A blocker that came and went between two samples still counts.
    var blockerChangedAt: @MainActor () -> ContinuousClock.Instant? = { nil }
    /// What the app can see of its agents and connecting tabs.
    var restartInventory: @MainActor () -> RestartInventory = { RestartInventory() }
    /// Tabs whose agent has reported through its hook since the given moment.
    var restartEvidence: @MainActor (Date) -> Set<TabID> = { _ in [] }
    /// Called once when a restart finishes with agents missing.
    var restartFinishedWithProblems: @MainActor (RestartReport) -> Void = { _ in }
    /// The current restart, or the result of the last one until it is dismissed.
    private(set) var restartReport: RestartReport?
    /// What the confirmation warns about, before there is a report.
    private(set) var restartPreview = RestartInventory()
    private var restartInventoryFrozen = false
    private var restartResultAnnounced = false
    private var restartFollow: Task<Void, Never>?
    private let restartClock: RestartClock
    private let restartResumeTimeout: TimeInterval
    /// The pid of a session owner that cannot restart itself, once the confirmation has looked.
    private(set) var serverRestartLegacyOwner: LegacyOwner?
    /// The confirmation is still finding out whether the owner can restart itself.
    private(set) var serverRestartProbing = false
    private var serverRestartProbeToken = 0
    /// This attempt restarts an owner that cannot be asked to, so Restart Now and Cancel act here.
    private var serverRestartLegacyActive = false
    private var serverRestartNowRequested = false
    /// Identifies one restart attempt. Every reply is checked against it after its await, so an
    /// answer that arrives after its attempt ended cannot act on the next one.
    private var serverRestartAttempt = 0
    /// A development build has no installed server to fall back on, but can still ask the running
    /// one to restart itself.
    var canRestartLocalServer: Bool {
        (serverRestarter != nil || serverActivation != nil) && !serverActivationInFlight
            && installation != .running && !isPreparingRestart
    }
    private var serverStartupRecovery: Task<Void, Never>?
    private(set) var serverUpdateStatus: String?
    private var retryServerActivation: ServerActivationRequest?
    var canRetryServerUpdate: Bool { retryServerActivation != nil && !serverActivationInFlight && installation != .running }

    private(set) var installation: Installation = .ready
    private(set) var installationOutput = ""
    /// The release the current install failure belongs to, so a newer one is not blamed for it.
    private var failedInstallVersion: AppVersion?
    private var outputData = Data()
    private let runUpgrade: UpgradeRunner
    private let readInstalledVersion: @MainActor () throws -> String
    private(set) var verifiedInstalledVersion: AppVersion?

    static let caskToken = "gordonbeeming/tap/myterm"
    static let checkInterval: TimeInterval = 60 * 60 * 24
    /// The elapsed check is cheap, so poll often enough that a machine waking from sleep does not
    /// wait another whole interval before noticing it is due.
    private static let pollInterval: TimeInterval = 60 * 60

    private static let automaticChecksKey = "updates.automaticChecks"
    private static let lastCheckedAtKey = "updates.lastCheckedAt"
    private static let completedServerReleaseKey = "updates.completedServerRelease"
    private static let serverRetryReleaseKey = "updates.serverRetryRelease"
    private static let serverRetryAtKey = "updates.serverRetryAt"
    private static let knownReleaseTagKey = "updates.knownRelease.tag"
    private static let knownReleaseURLKey = "updates.knownRelease.url"
    private static let knownAssetURLKey = "updates.knownRelease.assetURL"
    private static let knownAssetSHAKey = "updates.knownRelease.assetSHA256"
    private static let skippedVersionKey = "updates.skippedVersion"

    private(set) var status: Status = .idle
    private(set) var lastCheckedAt: Date?
    /// A release the user chose not to be reminded about. Only that exact version goes quiet: a
    /// newer release brings the badge back.
    private(set) var skippedVersion: AppVersion?

    var automaticallyChecks: Bool {
        didSet {
            guard automaticallyChecks != oldValue else { return }
            preferenceRoot.set(automaticallyChecks, forKey: Self.automaticChecksKey)
            if automaticallyChecks { startPolling() } else { stopPolling() }
        }
    }

    let currentVersion: String
    let installedChannel: UpdateCheck.Channel
    private(set) var selectedChannel: UpdateCheck.Channel
    var stableConfigurationChoice: ChannelConfigurationStore.StableChoice = .restoreStable {
        didSet { preferenceRoot.set(stableConfigurationChoice.rawValue, forKey: "updates.stableConfigurationChoice") }
    }
    private(set) var stagedUpdate: ApplicationUpdatePlan?
    /// A verified update to an earlier release, waiting for a person to accept what it hides.
    private(set) var pendingSwitchBack: PendingSwitchBack?
    private(set) var isPreparingRestart = false
    private let bundleURL: URL
    private let configurationDirectory: URL
    private let preferencesDomain: String
    private let preferenceRoot: UserDefaults
    private let suiteName: String
    private let usesInjectedDefaults: Bool
    private var checkGeneration = 0
    var needsStableConfigurationChoice: Bool { installedChannel == .beta && selectedChannel == .stable }
    var hasStableConfiguration: Bool {
        ChannelConfigurationStore(directory: configurationDirectory, preferencesDomain: preferencesDomain).hasStableSnapshot
    }
    var supportsInAppInstallation: Bool {
        if case .native = upgradeRoute { return true }
        return selectedChannel == .stable && upgradeCommand != nil
    }
    private let upgradeRoute: UpgradeRoute
    private let fetch: @Sendable (URL) async throws -> Data
    private var defaults: UserDefaults
    private let now: () -> Date
    private let poll = PollTimer()
    private var inFlightCheck: Task<Status, Never>?

    /// Selection belongs to the shared profile, while feed results belong to their own channel.
    init(
        channel: MyTermChannel = .active,
        currentVersion: String = Bundle.main.shortVersionString,
        releaseChannel: UpdateCheck.Channel = Bundle.main.releaseChannel,
        upgradeRoute: UpgradeRoute? = nil,
        defaults: UserDefaults? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        now: @escaping () -> Date = Date.init,
        fetch: (@Sendable (URL) async throws -> Data)? = nil,
        runUpgrade: UpgradeRunner? = nil,
        installedVersion: (@MainActor () throws -> String)? = nil,
        bundleURL: URL = Bundle.main.bundleURL,
        configurationDirectory: URL? = nil,
        serverActivation: ServerActivationRunner? = nil,
        serverRestarter: (any ServerRestarting)? = nil,
        legacyOwner: (any LegacyOwnerRestarting)? = nil,
        legacyRestartTimeout: Duration = .seconds(60),
        legacyQuietPeriod: Duration = .seconds(3),
        restartPollInterval: Duration = .seconds(1),
        restartReconnectTimeout: Duration = .seconds(60),
        restartClock: RestartClock = .continuous,
        restartResumeTimeout: TimeInterval = RestartReport.resumeTimeout
    ) {
        let injectedDefaults = defaults != nil
        let baseSuite = environment["MYTERM_USER_DEFAULTS_SUITE"] ?? channel.bundleIdentifier
        let root = defaults ?? Self.preferences(in: baseSuite)
        let selected = root.string(forKey: "updates.selectedChannel").flatMap(UpdateCheck.Channel.init) ?? releaseChannel
        let suiteName = baseSuite + (selected == .beta ? ".beta-updates" : "")
        let defaults = defaults ?? Self.preferences(in: suiteName)
        self.preferenceRoot = root
        self.stableConfigurationChoice = root.string(forKey: "updates.stableConfigurationChoice")
            .flatMap(ChannelConfigurationStore.StableChoice.init) ?? .restoreStable
        self.suiteName = baseSuite
        self.usesInjectedDefaults = injectedDefaults
        self.defaults = defaults
        self.currentVersion = currentVersion
        self.installedChannel = releaseChannel
        self.selectedChannel = selected
        self.bundleURL = bundleURL
        self.serverActivation = serverActivation
        self.serverRestarter = serverRestarter
        self.legacyOwner = legacyOwner
        self.legacyRestartTimeout = legacyRestartTimeout
        self.legacyQuietPeriod = legacyQuietPeriod
        self.restartPollInterval = restartPollInterval
        self.restartReconnectTimeout = restartReconnectTimeout
        self.restartClock = restartClock
        self.restartResumeTimeout = restartResumeTimeout
        self.configurationDirectory = configurationDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/myterm", isDirectory: true)
        #if MYTERM_RUST_RELEASE_REHEARSAL
        self.preferencesDomain = baseSuite
        #else
        self.preferencesDomain = channel.bundleIdentifier
        #endif
        self.now = now
        self.runUpgrade = runUpgrade ?? Self.runHeadlessUpgrade
        self.readInstalledVersion = installedVersion ?? {
            // Bundle caches its Info.plist, including the old version after brew replaces it.
            let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Info.plist")
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let values = plist as? [String: Any],
                  let version = values["CFBundleShortVersionString"] as? String else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return version
        }
        self.fetch = fetch ?? { url in
            var request = URLRequest(url: url)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 15
            return try await URLSession.shared.data(for: request).0
        }
        let isolatedProfile = environment["MYTERM_USER_DEFAULTS_SUITE"].map { !$0.isEmpty } == true
            || environment["MYTERM_APPLICATION_SUPPORT_DIRECTORY"].map { !$0.isEmpty } == true
        if upgradeRoute == nil, isolatedProfile {
            self.upgradeRoute = .releasePage
        } else if releaseChannel == .beta, let upgradeRoute, case .homebrew = upgradeRoute {
            self.upgradeRoute = .releasePage
        } else {
            self.upgradeRoute = upgradeRoute ?? Self.detectUpgradeRoute(bundleURL: bundleURL)
        }
        #if MYTERM_RUST_RELEASE_REHEARSAL
        automaticallyChecks = false
        #else
        automaticallyChecks = root.object(forKey: Self.automaticChecksKey) as? Bool ?? true
        #endif
        lastCheckedAt = defaults.object(forKey: Self.lastCheckedAtKey) as? Date
        skippedVersion = defaults.string(forKey: Self.skippedVersionKey).flatMap(AppVersion.init)
        // Only the check timestamp used to survive a relaunch, so a known update went quiet until
        // the next one fell due — up to a day of the app knowing and not saying.
        status = Self.restoredStatus(currentVersion: currentVersion, defaults: defaults, channel: selected, installedChannel: releaseChannel)
        if let path = root.string(forKey: "updates.stagedManifest") {
            do {
                let plan = try JSONDecoder().decode(ApplicationUpdatePlan.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
                if plan.channel == releaseChannel, AppVersion(plan.version) == AppVersion(currentVersion) {
                    root.removeObject(forKey: "updates.stagedManifest")
                } else {
                try ApplicationUpdate.validatePlan(plan, manifest: URL(fileURLWithPath: path))
                guard !FileManager.default.fileExists(atPath: plan.directory.appendingPathComponent("superseded").path) else {
                    throw ApplicationUpdateError.invalid("The previously prepared update was superseded. Check for updates again.")
                }
                guard plan.target == bundleURL, plan.sourceChannel == releaseChannel,
                      plan.channel == selected, plan.manifestURL.path == path else {
                    throw ApplicationUpdateError.invalid("The prepared update belongs to a different app or channel.")
                }
                stagedUpdate = plan
                verifiedInstalledVersion = AppVersion(plan.version)
                installation = .installed
                }
            } catch {
                root.removeObject(forKey: "updates.stagedManifest")
                installation = .failed("Could not restore the prepared update: \(error.localizedDescription)")
            }
        }
        if serverActivation != nil {
            serverStartupRecovery = Task { [weak self] in await self?.activateServer(.recover) }
        }
        if automaticallyChecks { startPolling() }
    }

    private static func preferences(in domain: String) -> UserDefaults {
        if domain == Bundle.main.bundleIdentifier { return .standard }
        return UserDefaults(suiteName: domain) ?? .standard
    }

    /// Channel changes discard in-flight responses and caches from the previous feed.
    func selectChannel(_ channel: UpdateCheck.Channel) {
        guard installation != .running, !serverActivationInFlight, !isPreparingRestart, channel != selectedChannel else { return }
        checkGeneration += 1
        inFlightCheck?.cancel()
        inFlightCheck = nil
        if let stagedUpdate {
            do {
                try ApplicationUpdate.validatePlan(stagedUpdate, manifest: stagedUpdate.manifestURL)
                try ApplicationUpdate.retirePreparedUpdate(stagedUpdate)
            }
            catch { installation = .failed("Could not discard the staged update: \(error.localizedDescription)"); return }
        }
        stagedUpdate = nil
        preferenceRoot.removeObject(forKey: "updates.stagedManifest")
        verifiedInstalledVersion = nil
        installation = .ready
        retryServerActivation = nil
        selectedChannel = channel
        if needsStableConfigurationChoice && !hasStableConfiguration { stableConfigurationChoice = .tryBeta }
        preferenceRoot.set(channel.rawValue, forKey: "updates.selectedChannel")
        if !usesInjectedDefaults {
            defaults = Self.preferences(in: suiteName + (channel == .beta ? ".beta-updates" : ""))
        }
        lastCheckedAt = nil
        skippedVersion = nil
        status = .idle
        defaults.removeObject(forKey: Self.lastCheckedAtKey)
        defaults.removeObject(forKey: Self.skippedVersionKey)
        forgetKnownRelease()
    }

    /// Verify the staged bundle off the UI thread and prepare its private detached installation process.
    func preparedRestartProcess(relaunch: Bool = true) async throws -> Process? {
        guard !isPreparingRestart else { throw ApplicationUpdateError.invalid("Restart verification is already in progress.") }
        isPreparingRestart = true
        defer { isPreparingRestart = false }
        try validateRestart()
        guard var plan = stagedUpdate else { return nil }
        let verificationPlan = plan
        try await Task.detached {
            try ApplicationUpdate.validate(verificationPlan.staged, version: verificationPlan.version, channel: verificationPlan.channel)
            try ApplicationUpdate.verifySignature(verificationPlan.agentURL, identifier: ApplicationUpdate.bundleIdentifier + ".update-agent")
        }.value
        try Task.checkCancellation()
        plan.stableChoice = needsStableConfigurationChoice ? stableConfigurationChoice : nil
        plan.relaunch = relaunch
        try ApplicationUpdate.validatePlan(plan, manifest: plan.manifestURL)
        try plan.save()
        let helper = Process()
        helper.executableURL = plan.agentURL
        helper.arguments = [plan.manifestURL.path, String(ProcessInfo.processInfo.processIdentifier)]
        return helper
    }

    /// A deleted or tampered handoff must not trap ordinary Quit or channel selection.
    func disarmPreparedUpdate(_ reason: String) {
        stagedUpdate = nil
        verifiedInstalledVersion = nil
        preferenceRoot.removeObject(forKey: "updates.stagedManifest")
        installation = .failed(reason)
    }

    /// The release the sidebar badge advertises. A skipped version stays in `status`, so "Check for
    /// Updates…" still reports it when asked.
    var unskippedRelease: AppRelease? {
        guard let release = status.release, release.version != skippedVersion else { return nil }
        return release
    }

    func skip(_ release: AppRelease) {
        skippedVersion = release.version
        defaults.set(release.version.description, forKey: Self.skippedVersionKey)
    }

    var isDueForCheck: Bool {
        guard let lastCheckedAt else { return true }
        return now().timeIntervalSince(lastCheckedAt) >= Self.checkInterval
    }

    /// The action offered alongside a found update.
    var upgradeActionTitle: String {
        switch upgradeRoute {
        case .homebrew: "Update Now"
        case .releasePage: "Open the Release"
        case .native: "Update Now"
        }
    }

    var upgradeCommand: String? {
        guard selectedChannel == .stable, case .homebrew(let command) = upgradeRoute else { return nil }
        return command
    }

    var canRestartAfterUpdate: Bool {
        installation != .running && !isPreparingRestart && verifiedInstalledVersion != nil
    }

    /// Check the current source, staged handoff and recovery choice before allowing an update restart.
    func validateRestart() throws {
        if let stagedUpdate {
            guard !FileManager.default.fileExists(atPath: stagedUpdate.directory.appendingPathComponent("superseded").path) else {
                throw ApplicationUpdateError.invalid("The prepared update was superseded. Check for updates again.")
            }
            try ApplicationUpdate.validatePlan(stagedUpdate, manifest: stagedUpdate.manifestURL)
            try ApplicationUpdate.validateSource(stagedUpdate)
            guard !needsStableConfigurationChoice || stableConfigurationChoice == .tryBeta || hasStableConfiguration else {
                throw ApplicationUpdateError.invalid("A stable configuration snapshot is required before returning to stable.")
            }
            return
        }
        guard let verifiedInstalledVersion,
              let diskVersion = AppVersion(try readInstalledVersion()), diskVersion >= verifiedInstalledVersion else {
            throw NSError(domain: "MyTermUpdate", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The installed update could not be verified. Try installing again before restarting."
            ])
        }
    }

    /// Derive the displayed state for this release without confusing it with a different staged update.
    func installation(for release: AppRelease) -> Installation {
        if installation == .running { return .running }
        if let stagedUpdate, stagedUpdate.version == release.version.description, stagedUpdate.channel == release.channel {
            return .installed
        }
        if stagedUpdate == nil, let verifiedInstalledVersion, verifiedInstalledVersion >= release.version { return .installed }
        if case .failed = installation, isSupersededFailure(by: release) { return .ready }
        return installation == .installed ? .ready : installation
    }

    private func isSupersededFailure(by release: AppRelease) -> Bool {
        guard let failedInstallVersion else { return false }
        return release.version > failedInstallVersion
    }

    /// Installation is independent of checking: a timer cannot erase progress or enable a second brew.
    func install(release requestedRelease: AppRelease? = nil) async {
        guard installation != .running, !serverActivationInFlight, supportsInAppInstallation,
              pendingSwitchBack == nil else { return }
        guard var release = requestedRelease ?? status.release else {
            installation = .failed("Check for an available update before installing.")
            return
        }
        guard release.channel == selectedChannel else {
            installation = .failed("That update belongs to a different release channel. Check for updates again.")
            return
        }
        guard installation(for: release) != .installed else { return }
        failedInstallVersion = release.version
        if needsStableConfigurationChoice && stableConfigurationChoice == .restoreStable && !hasStableConfiguration {
            installation = .failed("No stable configuration snapshot is available. Keep this app installed and restore a stable backup before switching.")
            return
        }
        installation = .running
        outputData = Data()
        installationOutput = ""
        do {
            if case .native = upgradeRoute {
                if release.asset == nil {
                    let data = try await fetch(release.channel.endpoint)
                    guard let refreshed = try UpdateCheck.availability(currentVersion: currentVersion,
                        latestReleaseJSON: data, channel: release.channel, installedChannel: installedChannel).release,
                          refreshed.tag == release.tag, refreshed.asset != nil else {
                        throw ApplicationUpdateError.invalid("The release changed or its verified download is not ready. Check for updates again.")
                    }
                    release = refreshed
                    remember(refreshed)
                }
                if installedChannel == .stable, release.channel == .beta {
                    try ChannelConfigurationStore(directory: configurationDirectory, preferencesDomain: preferencesDomain).checkStableCapture()
                }
                let prepared = try await ApplicationUpdate.prepare(release: release, target: bundleURL,
                    sourceChannel: installedChannel, sourceVersion: currentVersion, configurationDirectory: configurationDirectory,
                    preferencesDomain: preferencesDomain,
                    stableChoice: needsStableConfigurationChoice ? stableConfigurationChoice : nil) { [weak self] message in
                        await self?.appendOutput(Data((message + "\n").utf8))
                    }
                switch ServerSwitchBack.verdict(
                    currentVersion: prepared.sourceVersion, targetVersion: prepared.version, target: prepared.staged,
                    restoreDirectory: ServerSwitchBack.bundledRestoreDirectory(
                        configurationDirectory: prepared.configurationDirectory)) {
                case .goAhead:
                    try await accept(prepared, release: release)
                case .wait(let reason):
                    discard(prepared)
                    throw ApplicationUpdateError.invalid(reason)
                case .confirm(let hidden, let message):
                    pendingSwitchBack = PendingSwitchBack(plan: prepared, release: release,
                                                          hidden: hidden, message: message)
                    installation = .ready
                }
                return
            }
            guard let command = upgradeCommand else { throw ApplicationUpdateError.invalid("No installer is available.") }
            // Homebrew installs a bundle that can't be looked at first.
            if let reason = ServerSwitchBack.refusal(
                currentVersion: currentVersion.description, targetVersion: release.version.description, target: nil,
                restoreDirectory: ServerSwitchBack.bundledRestoreDirectory(configurationDirectory: configurationDirectory)) {
                throw ApplicationUpdateError.invalid(reason)
            }
            let code = try await runUpgrade(command) { [weak self] data in
                await self?.appendOutput(data)
            }
            guard code == 0 else {
                installation = .failed("Homebrew exited with status \(code). See the update log for details.")
                return
            }
            guard let version = AppVersion(try readInstalledVersion()), version >= release.version else {
                installation = .failed("Homebrew finished, but version \(release.version) is not installed yet. Try again once the cask is available.")
                return
            }
            await activateServer(.installed(bundleURL, release))
            verifiedInstalledVersion = version
            installation = .installed
        } catch {
            installation = .failed(error.localizedDescription)
        }
    }

    func confirmSwitchBack() async {
        guard let pending = pendingSwitchBack else { return }
        pendingSwitchBack = nil
        installation = .running
        var plan = pending.plan
        plan.acceptedHiddenConversations = pending.hidden
        do {
            // Asked again: something can have started while the question was up.
            try ApplicationUpdate.checkSwitchBack(plan)
            try plan.save()
            try await accept(plan, release: pending.release)
        } catch {
            discard(plan)
            installation = .failed(error.localizedDescription)
        }
    }

    func cancelSwitchBack() {
        guard let pending = pendingSwitchBack else { return }
        pendingSwitchBack = nil
        discard(pending.plan)
        installation = .ready
    }

    /// Takes a verified update as the one to install when the app quits.
    private func accept(_ prepared: ApplicationUpdatePlan, release: AppRelease) async throws {
        do {
            if let previous = stagedUpdate { try ApplicationUpdate.retirePreparedUpdate(previous) }
        } catch {
            discard(prepared)
            throw error
        }
        if release.channel == installedChannel {
            await activateServer(.installed(prepared.staged, release))
        }
        stagedUpdate = prepared
        verifiedInstalledVersion = release.version
        preferenceRoot.set(prepared.manifestURL.path, forKey: "updates.stagedManifest")
        installation = .installed
    }

    private func discard(_ prepared: ApplicationUpdatePlan) {
        do { try ApplicationUpdate.retirePreparedUpdate(prepared) }
        catch { installationOutput += "\nCould not discard unused prepared update: \(error.localizedDescription)" }
    }

    private func activateServer(_ request: ServerActivationRequest) async {
        switch request {
        case .recover: break
        case .restart, .download, .installed, .installedAtStartup, .confirmedChannel: await serverStartupRecovery?.value
        }
        guard let serverActivation else { return }
        if case .restart = request, !canRestartLocalServer { return }
        if case .download(let release, automatic: true) = request {
            guard automaticallyChecks, selectedChannel == installedChannel,
                  release.channel == installedChannel, installation != .running,
                  release.version != skippedVersion,
                  release.tag != defaults.string(forKey: Self.completedServerReleaseKey) else { return }
            if serverActivationInFlight {
                deferServerUpdate(release)
                return
            }
        }
        guard !serverActivationInFlight else { return }
        serverActivationInFlight = true
        defer { serverActivationInFlight = false }
        let release: AppRelease?
        if case .download(let download, _) = request { release = download }
        else { release = nil }
        switch request {
        case .recover: break
        case .restart: serverUpdateStatus = "Restarting the local server…"
        case .download, .installed, .confirmedChannel: serverUpdateStatus = "Preparing the local server update…"
        case .installedAtStartup: break
        }
        do {
            if let status = try await serverActivation(request) {
                serverUpdateStatus = status
                retryServerActivation = nil
                if let release { completeServerUpdate(release) }
            } else if let release {
                deferServerUpdate(release)
            }
        } catch {
            if let release {
                if error is MacServerActivationRejection { completeServerUpdate(release) }
                else { deferServerUpdate(release) }
            }
            serverUpdateStatus = "Local server update: \(error.localizedDescription)"
            retryServerActivation = request
        }
    }

    private func completeServerUpdate(_ release: AppRelease) {
        defaults.set(release.tag, forKey: Self.completedServerReleaseKey)
        defaults.removeObject(forKey: Self.serverRetryReleaseKey)
        defaults.removeObject(forKey: Self.serverRetryAtKey)
    }

    private func deferServerUpdate(_ release: AppRelease) {
        defaults.set(release.tag, forKey: Self.serverRetryReleaseKey)
        defaults.set(now().addingTimeInterval(Self.pollInterval), forKey: Self.serverRetryAtKey)
    }

    func confirmedServerStartup(channelChange: ApplicationUpdatePlan?, previousServer: MacServerProvenance.Manifest?) async {
        if let channelChange, channelChange.sourceChannel != channelChange.channel {
            await activateServer(.confirmedChannel(app: bundleURL, previous: previousServer, channel: channelChange.channel))
        } else if automaticallyChecks && supportsInAppInstallation {
            await activateServer(.installedAtStartup(bundleURL, automatic: true))
        }
        if supportsInAppInstallation { await checkIfDue() }
    }

    func retryServerUpdate() async {
        guard canRetryServerUpdate, let retryServerActivation else { return }
        switch retryServerActivation {
        case .download(let release, _): await activateServer(.download(release, automatic: false))
        case .installedAtStartup(let app, _): await activateServer(.installedAtStartup(app, automatic: false))
        case .restart: beginLocalServerRestart()
        case .recover, .installed, .confirmedChannel: await activateServer(retryServerActivation)
        }
    }

    /// Asks for confirmation before anything is sent: a restart stops every shell, so the person
    /// agrees first.
    func beginLocalServerRestart() {
        guard canRestartLocalServer else { return }
        restartPreview = restartInventory()
        serverRestartPhase = .confirming
        serverRestartLegacyOwner = nil
        serverRestartProbeToken += 1
        guard let serverRestarter, let legacyOwner else {
            serverRestartProbing = false
            return
        }
        // The confirmation words a legacy owner's restart differently, so find out before it can be
        // agreed to.
        serverRestartProbing = true
        let token = serverRestartProbeToken
        Task { @MainActor [weak self] in
            var owner: LegacyOwner?
            do {
                if case .unsupported = try await serverRestarter.send(.status) {
                    owner = try await legacyOwner.owner()
                }
            } catch {
                // Only the wording depends on this. The attempt looks again, and asks again if it
                // finds an owner this wording did not describe.
                owner = nil
            }
            guard let self, token == self.serverRestartProbeToken, self.serverRestartPhase == .confirming else { return }
            self.serverRestartLegacyOwner = owner
            self.serverRestartProbing = false
        }
    }

    func dismissLocalServerRestartConfirmation() {
        guard serverRestartPhase == .confirming else { return }
        serverRestartProbeToken += 1
        serverRestartProbing = false
        serverRestartLegacyOwner = nil
        serverRestartPhase = phaseAfterConfirmation
    }

    /// Where the window returns to when a confirmation is dismissed, which may be a restart still
    /// bringing agents back.
    private var phaseAfterConfirmation: ServerRestartPhase {
        guard let restartReport, restartReport.stage == .resuming, !restartReport.isFinished else { return .idle }
        return .resuming
    }

    /// Takes down the result. Nothing else does, so it can be read after the window was closed.
    func dismissRestartReport() {
        restartFollow?.cancel()
        restartFollow = nil
        restartReport = nil
        if serverRestartPhase == .resuming { serverRestartPhase = .idle }
    }

    /// Marks a row as being resumed again and keeps following it.
    func recordRestartRetry(_ tabID: TabID) {
        guard var report = restartReport, report.stage == .resuming else { return }
        report.retry(tabID, at: now())
        restartResultAnnounced = false
        publish(report)
        follow()
    }

    /// Asks the server to restart once its agents are idle, then follows it until it is back.
    func confirmLocalServerRestart() async {
        guard serverRestartPhase == .confirming, !serverRestartProbing, canRestartLocalServer else { return }
        serverRestartPhase = .requesting
        await serverStartupRecovery?.value
        guard !serverActivationInFlight else {
            serverRestartPhase = .idle
            return
        }
        serverActivationInFlight = true
        serverRestartCancelled = false
        serverRestartBegan = false
        serverRestartOwner = nil
        serverRestartLostConnection = false
        serverRestartReconnecting = false
        serverRestartConcluded = nil
        serverRestartActionInFlight = false
        serverRestartActionError = nil
        serverRestartNowRequested = false
        serverRestartLegacyActive = false
        serverRestartAttempt += 1
        restartFollow?.cancel()
        restartFollow = nil
        restartInventoryFrozen = false
        restartResultAnnounced = false
        restartReport = RestartReport(inventory: restartInventory(), now: now(), timeout: restartResumeTimeout)
        retryServerActivation = nil
        serverUpdateStatus = "Asking the local server to restart…"
        var outcome = await driveServerRestart()
        serverRestartLegacyActive = false
        serverRestartAttempt += 1
        serverRestartActionError = nil
        serverRestartActionInFlight = false
        serverActivationInFlight = false
        serverRestartReconnecting = false
        if case .needsLegacyConfirmation(let owner) = outcome {
            // The person agreed to different wording. Ask again with the right one before anything
            // is stopped.
            serverRestartLegacyOwner = owner
            restartReport = nil
            restartPreview = restartInventory()
            serverRestartPhase = .confirming
            serverUpdateStatus = nil
            return
        }
        serverRestartLegacyOwner = nil
        serverRestartPhase = .idle
        if case .useFrontendRestart = outcome {
            // A server that predates restart requests can still have its frontend restarted by the
            // installed manager, as before.
            restartReport = nil
            if serverActivation != nil {
                await activateServer(.restart)
                return
            }
            outcome = .failed("This development server predates restart requests. Rebuild and relaunch it first.")
        }
        switch outcome {
        case .restarted:
            serverUpdateStatus = "The local server restarted. Panes and agents resume as they reconnect."
            beginFollowingResumes()
        case .cancelled:
            serverUpdateStatus = "Restart cancelled. The local server is still running."
            restartReport = nil
        case .noLongerPending:
            serverUpdateStatus = "The restart is no longer pending."
            restartReport = nil
        case .failed(let reason):
            serverUpdateStatus = "Local server restart: \(reason)"
            // Shells only stop once a restart has begun, and only then is there anything to report.
            if serverRestartBegan || serverRestartLostConnection { restartReport?.serverFailed(reason) }
            else { restartReport = nil }
            if serverRestarter != nil, serverActivation != nil { retryServerActivation = .restart }
        case .useFrontendRestart, .needsLegacyConfirmation:
            break
        }
    }

    private func beginFollowingResumes() {
        guard var report = restartReport else { return }
        // With no agents to account for there is nothing to follow.
        guard report.total > 0 else {
            restartReport = nil
            return
        }
        report.beginResuming(at: now())
        report.recordResumes(nil, live: restartEvidence(report.evidenceSince ?? now()), now: now())
        publish(report)
        follow()
    }

    private func publish(_ report: RestartReport) {
        restartReport = report
        if report.isFinished {
            if serverRestartPhase == .resuming { serverRestartPhase = .idle }
            if report.problemCount > 0, !restartResultAnnounced {
                restartResultAnnounced = true
                restartFinishedWithProblems(report)
            }
        } else if serverRestartPhase == .idle {
            serverRestartPhase = .resuming
        }
    }

    /// Keeps asking until every agent is back, the result is dismissed or another restart begins.
    /// A finished result is asked about less often, since only a late success can change it.
    private func follow() {
        restartFollow?.cancel()
        let attempt = serverRestartAttempt
        let restarter = serverRestarter
        let interval = restartPollInterval
        let clock = restartClock
        restartFollow = Task { @MainActor [weak self] in
            var finishedAt: Date?
            while !Task.isCancelled {
                guard let report = self?.restartReport, let time = self?.now(), report.needsFollowing else { return }
                if report.isFinished {
                    let finished = finishedAt ?? time
                    finishedAt = finished
                    // The result can stay open for days, and most problems in it never change.
                    guard time.timeIntervalSince(finished) < Self.lateSuccessWindow else { return }
                } else {
                    finishedAt = nil
                }
                do { try await clock.sleep(report.isFinished ? interval * 5 : interval) }
                catch { return }
                var resumes: [ServerRestartResume]?
                do {
                    if let restarter, case .status(let status) = try await restarter.send(.status) {
                        resumes = status.resumes
                    }
                } catch {
                    // The app's own hook reports and the timeout still move the report on.
                    Self.restartLog.debug("Could not ask about resumed agents: \(error.localizedDescription, privacy: .public)")
                }
                guard !Task.isCancelled, let self, attempt == self.serverRestartAttempt,
                      var current = self.restartReport, let since = current.evidenceSince else { return }
                current.recordResumes(resumes, live: self.restartEvidence(since), now: self.now())
                self.publish(current)
            }
        }
    }

    /// How long after the result an agent coming back by other means still updates it.
    private static let lateSuccessWindow: TimeInterval = 10 * 60
    private static let restartLog = Logger(subsystem: "com.gordonbeeming.myterm", category: "server-restart")

    /// Skips the wait for busy agents. Idempotent on the server, so a repeat click is harmless. It
    /// names the owner that was waited on, so it cannot restart a server that already restarted.
    func restartLocalServerNow() async {
        if serverRestartLegacyActive {
            if case .waiting = serverRestartPhase { serverRestartNowRequested = true }
            return
        }
        guard case .waiting = serverRestartPhase, !serverRestartActionInFlight, let serverRestarter else { return }
        let attempt = serverRestartAttempt
        serverRestartActionInFlight = true
        serverRestartActionError = nil
        // The agents about to be interrupted are the ones to account for.
        restartInventoryFrozen = true
        defer { if attempt == serverRestartAttempt { serverRestartActionInFlight = false } }
        do {
            let answer = try await serverRestarter.send(.now, ownerPid: serverRestartOwner)
            guard attempt == serverRestartAttempt else { return }
            if case .status(let status) = answer { record(status) }
        } catch is ServerRestartAcknowledgementLost {
            guard attempt == serverRestartAttempt else { return }
            // A restart that begins at once closes the connection its answer travels on.
            serverRestartLostConnection = true
            restartReport?.shellsMayStop(at: self.now())
            serverRestartReconnecting = true
        } catch {
            guard attempt == serverRestartAttempt else { return }
            restartInventoryFrozen = false
            serverRestartActionError = "Restart Now failed: \(error.localizedDescription) The restart is still waiting."
        }
    }

    /// Drops a restart that is still waiting for agents. One that has begun cannot be stopped, and
    /// the server's reply says so.
    func cancelLocalServerRestart() async {
        switch serverRestartPhase {
        case .confirming:
            serverRestartPhase = phaseAfterConfirmation
        case .waiting:
            if serverRestartLegacyActive {
                serverRestartCancelled = true
                serverRestartPhase = .idle
                return
            }
            guard !serverRestartActionInFlight, let serverRestarter else { return }
            let attempt = serverRestartAttempt
            serverRestartActionInFlight = true
            serverRestartActionError = nil
            defer { if attempt == serverRestartAttempt { serverRestartActionInFlight = false } }
            do {
                let answer = try await serverRestarter.send(.cancel, ownerPid: serverRestartOwner)
                guard attempt == serverRestartAttempt, case .status(let status) = answer else { return }
                if let outcome = conclude(status), case .restarted = outcome {
                    serverRestartConcluded = outcome
                } else if status.state == .none {
                    serverRestartCancelled = true
                    serverRestartPhase = .idle
                } else {
                    record(status)
                }
            } catch is ServerRestartAcknowledgementLost {
                guard attempt == serverRestartAttempt else { return }
                serverRestartLostConnection = true
                restartReport?.shellsMayStop(at: self.now())
                serverRestartReconnecting = true
            } catch {
                guard attempt == serverRestartAttempt else { return }
                serverRestartActionError = "Cancel failed: \(error.localizedDescription) The restart is still pending."
            }
        case .idle, .requesting, .restarting, .resuming:
            break
        }
    }

    /// Takes in a reply to Restart Now: it either decides the attempt or moves the phase.
    private func record(_ status: ServerRestartStatus) {
        serverRestartReconnecting = false
        if let outcome = conclude(status) { serverRestartConcluded = outcome } else { apply(status) }
    }

    /// A phase only moves forward within one attempt: once the server has said it is restarting, a
    /// late `waiting` reply must not bring back a Restart Now that no longer does anything. Only an
    /// explicit `restarting` reply moves it there; a failed poll alone does not.
    private func apply(_ status: ServerRestartStatus) {
        switch status.state {
        case .none: break
        case .waiting:
            guard !serverRestartBegan else { break }
            if !restartInventoryFrozen { restartReport?.refresh(restartInventory()) }
            restartReport?.recordWaiting(blockingCount: status.busy, blockers: status.agents, now: now())
            serverRestartPhase = .waiting(busy: status.busy)
        case .restarting:
            serverRestartBegan = true
            restartReport?.beginRestarting(at: now())
            serverRestartPhase = .restarting
        }
    }

    /// Decides whether a reply ends the attempt. The restart worked when a different session owner
    /// answers; the same owner answering `none` means the restart was withdrawn or never took.
    private func conclude(_ status: ServerRestartStatus) -> ServerRestartOutcome? {
        if status.state != .restarting, let before = serverRestartOwner,
           let now = status.ownerIdentity, now != before {
            return .restarted
        }
        guard status.state == .none else { return nil }
        if let error = status.error { return .failed(error) }
        if serverRestartOwner != nil, status.ownerIdentity != nil { return .noLongerPending }
        // Without owner identities, a restart that was seen beginning, or whose connection was lost,
        // is taken to have finished.
        return serverRestartBegan || serverRestartLostConnection ? .restarted : .noLongerPending
    }

    private enum ServerRestartOutcome {
        case restarted, cancelled, noLongerPending
        case useFrontendRestart
        /// An older owner was found that the confirmation did not describe.
        case needsLegacyConfirmation(LegacyOwner)
        case failed(String)
    }

    private func driveServerRestart() async -> ServerRestartOutcome {
        guard let serverRestarter else { return .useFrontendRestart }
        // The server restarts itself from the definition its job manager holds, so that has to be
        // current before it is asked to. Nothing is requested if it cannot be made so.
        do { try await serverRestarter.prepare() }
        catch { return .failed("Could not prepare the local server: \(error.localizedDescription)") }
        // Every attempt starts from a known owner, so a lost answer later cannot be mistaken for a
        // restart. A server that cannot give one is not asked to restart.
        let baseline: ServerRestartStatus
        do {
            switch try await serverRestarter.send(.status) {
            case .unsupported:
                guard let legacyOwner else { return .useFrontendRestart }
                // Always looked up afresh: what the confirmation found may be stale or may have been
                // inconclusive, and only a lookup that succeeds and finds nothing may fall back.
                let found: LegacyOwner?
                do { found = try await legacyOwner.owner() }
                catch { return .failed("Could not find the local server's session owner: \(error.localizedDescription)") }
                guard let found else { return .useFrontendRestart }
                // Consent given to the usual wording does not cover this restart.
                if serverRestartLegacyOwner == nil { return .needsLegacyConfirmation(found) }
                return await driveLegacyRestart(owner: found, via: legacyOwner)
            case .status(let status): baseline = status
            }
        } catch {
            return .failed(error.localizedDescription)
        }
        // Every server that understands restart requests reports its owner. Without one the request
        // could not be scoped to the owner that was waited on, so none is sent.
        guard let owner = baseline.ownerIdentity else {
            return .failed("The local server did not say which session owner it is running, so a restart can’t be tied to it. Update the local server and try again.")
        }
        serverRestartOwner = owner
        if baseline.state == .restarting {
            apply(baseline)
        } else {
            do {
                switch try await serverRestarter.send(.whenIdle, ownerPid: serverRestartOwner) {
                case .unsupported: return .useFrontendRestart
                case .status(let status):
                    if let outcome = conclude(status) { return outcome }
                    apply(status)
                }
            } catch is ServerRestartAcknowledgementLost {
                // A fast restart closes the connection its answer travels on.
                serverRestartLostConnection = true
                restartReport?.shellsMayStop(at: self.now())
                serverRestartReconnecting = true
                serverRestartPhase = .waiting(busy: baseline.busy)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
        var unreachableSince: ContinuousClock.Instant?
        while true {
            if serverRestartCancelled { return .cancelled }
            if let concluded = serverRestartConcluded { return concluded }
            do { try await restartClock.sleep(restartPollInterval) }
            catch { return .failed("The restart was interrupted.") }
            if serverRestartCancelled { return .cancelled }
            if let concluded = serverRestartConcluded { return concluded }
            do {
                switch try await serverRestarter.send(.status) {
                case .unsupported: return .failed("The server stopped answering restart requests.")
                case .status(let status):
                    unreachableSince = nil
                    serverRestartReconnecting = false
                    // Restart Now or Cancel may have decided the attempt while this poll was in flight.
                    if serverRestartCancelled { return .cancelled }
                    if let concluded = serverRestartConcluded { return concluded }
                    if let outcome = conclude(status) { return outcome }
                    apply(status)
                }
            } catch {
                // The server leaves while it restarts, so a lost connection is most likely the
                // restart, but it may only be a stall. Keep the phase and keep asking: the owner's
                // pid decides which it was once an answer arrives.
                let now = restartClock.now()
                let since = unreachableSince ?? now
                unreachableSince = since
                if since.duration(to: now) > restartReconnectTimeout {
                    return .failed("The local server did not come back after restarting: \(error.localizedDescription)")
                }
                serverRestartLostConnection = true
                restartReport?.shellsMayStop(at: self.now())
                serverRestartReconnecting = true
            }
        }
    }

    /// Restarts an owner that cannot be asked to: wait on the app's own agent state, retire the owner
    /// with the selected release's command, then wait for a new owner that answers. The panes and
    /// agents come back through the app's own reconnect and resume, since this owner saved nothing.
    private func driveLegacyRestart(owner: LegacyOwner, via legacyOwner: any LegacyOwnerRestarting) async -> ServerRestartOutcome {
        serverRestartOwner = owner.pid
        serverRestartLegacyActive = true
        let clock = restartClock
        // Reports can be missing as well as zero, and a busy moment can fall between two samples, so
        // nothing counts as idle until the count has been zero, with no blocker appearing, for a stretch.
        var zeroSince: ContinuousClock.Instant?
        var retirement: LegacyRetirement?
        while true {
            if serverRestartCancelled { return .cancelled }
            let blocking = agentBlockingCount()
            if serverRestartNowRequested { break }
            let inventory = restartInventory()
            restartReport?.refresh(inventory)
            restartReport?.recordWaiting(blockingCount: max(0, blocking - inventory.connecting.count),
                                         blockers: nil, now: now())
            if blocking == 0 {
                let zero = zeroSince ?? clock.now()
                zeroSince = zero
                let start = max(zero, blockerChangedAt() ?? zero)
                if start.duration(to: clock.now()) >= legacyQuietPeriod {
                    // Verification takes time, so readiness is checked again once it is done.
                    if retirement == nil {
                        do { retirement = try await legacyOwner.prepareRetirement(of: owner) }
                        catch { return .failed("Could not stop the old local server: \(error.localizedDescription)") }
                    }
                    if serverRestartCancelled { return .cancelled }
                    if serverRestartNowRequested { break }
                    let changed = blockerChangedAt()
                    if agentBlockingCount() == 0, changed.map({ $0 <= start }) ?? true { break }
                    zeroSince = nil
                    continue
                }
            } else {
                zeroSince = nil
            }
            serverRestartPhase = .waiting(busy: blocking)
            do { try await clock.sleep(restartPollInterval) }
            catch { return .failed("The restart was interrupted.") }
        }
        if serverRestartCancelled { return .cancelled }
        serverRestartPhase = .restarting
        serverRestartBegan = true
        restartReport?.beginRestarting(at: now())
        do {
            let ready: LegacyRetirement
            if let retirement { ready = retirement }
            else { ready = try await legacyOwner.prepareRetirement(of: owner) }
            try await ready.execute()
        } catch { return .failed("Could not stop the old local server: \(error.localizedDescription)") }
        let deadline = clock.now().advanced(by: legacyRestartTimeout)
        var lastError: String?
        repeat {
            do { try await clock.sleep(restartPollInterval) }
            catch { return .failed("The restart was interrupted.") }
            var usable = false
            do {
                if let current = try await legacyOwner.owner(), current.pid != owner.pid {
                    usable = await newOwnerAnswers(current.pid, lastError: &lastError)
                }
            } catch {
                // Between the old owner leaving and the new one starting there is nothing to ask.
                lastError = error.localizedDescription
            }
            // A result that arrives after the deadline is a timeout, not a success.
            if usable, clock.now() < deadline { return .restarted }
        } while clock.now() < deadline
        return .failed("The local server did not restart within a minute.\(lastError.map { " \($0)" } ?? "")")
    }

    /// A new owner that is running is not yet a server that is usable: the public socket has to
    /// answer, and agree on which owner it fronts.
    private func newOwnerAnswers(_ pid: UInt32, lastError: inout String?) async -> Bool {
        guard let serverRestarter else { return true }
        do {
            guard case .status(let status) = try await serverRestarter.send(.status) else { return false }
            return status.ownerIdentity == nil || status.ownerIdentity == pid
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func updateLocalServer() async {
        guard canManageLocalServer else { return }
        guard selectedChannel == installedChannel else {
            serverUpdateStatus = "Install the selected release channel in MyTerm before updating its local server."
            return
        }
        let result = await check()
        guard canManageLocalServer, selectedChannel == installedChannel else { return }
        switch result {
        case .available(let release) where release.channel == installedChannel && release.asset != nil:
            await activateServer(.download(release, automatic: false))
        case .upToDate:
            await activateServer(.installedAtStartup(bundleURL, automatic: false))
        case .failed(let reason):
            serverUpdateStatus = "Local server update: \(reason)"
        case .available:
            serverUpdateStatus = "A verified download for the installed channel is unavailable."
        case .idle, .checking:
            break
        }
    }

    private func appendOutput(_ data: Data) {
        outputData.append(data)
        // A long Homebrew log should not grow the app's memory without bound.
        if outputData.count > 65_536 { outputData = Data(outputData.suffix(65_536)) }
        installationOutput = String(decoding: outputData, as: UTF8.self)
    }

    nonisolated static func runHeadlessUpgrade(
        command: String,
        output: @escaping @Sendable (Data) async -> Void
    ) async throws -> Int32 {
        try await Task.detached {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            var environment = ProcessInfo.processInfo.environment
            environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            environment["HOMEBREW_NO_COLOR"] = "1"
            process.environment = environment
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = pipe
            try process.run()
            pipe.fileHandleForWriting.closeFile()
            while true {
                let data = pipe.fileHandleForReading.availableData
                if data.isEmpty { break }
                await output(data)
            }
            pipe.fileHandleForReading.closeFile()
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    /// Concurrent callers join the check already running rather than starting a second one.
    ///
    /// "Check Now" during an automatic poll would otherwise leave two checks in flight, and
    /// whichever response landed last would win — which is not necessarily the one asked for last.
    @discardableResult
    func check() async -> Status {
        let generation = checkGeneration
        if let inFlightCheck { return await inFlightCheck.value }
        let task = Task { @MainActor in await performCheck() }
        inFlightCheck = task
        let result = await task.value
        if checkGeneration == generation { inFlightCheck = nil }
        return result
    }

    /// Ignore late responses from a previous channel and persist only releases belonging to the current selection.
    private func performCheck() async -> Status {
        let generation = checkGeneration
        let channel = selectedChannel
        status = .checking
        do {
            let data = try await fetch(channel.endpoint)
            guard generation == checkGeneration, channel == selectedChannel else { return status }
            let availability = try UpdateCheck.availability(
                currentVersion: currentVersion,
                latestReleaseJSON: data,
                channel: channel,
                installedChannel: installedChannel
            )
            switch availability {
            case .upToDate(let version):
                status = .upToDate(version)
                forgetKnownRelease()
            case .available(let release):
                status = .available(release)
                remember(release)
                if case .failed = installation, isSupersededFailure(by: release) {
                    installation = .ready
                    failedInstallVersion = nil
                }
            }
        } catch {
            guard generation == checkGeneration else { return status }
            status = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        // Record the attempt either way. A failed check that immediately retried on every poll
        // would hammer the API while offline.
        lastCheckedAt = now()
        defaults.set(lastCheckedAt, forKey: Self.lastCheckedAtKey)
        return status
    }

    func checkIfDue() async {
        guard automaticallyChecks else { return }
        let latest = isDueForCheck ? await check().release : nil
        let cached = Self.restoredStatus(currentVersion: currentVersion, defaults: defaults,
                                         channel: selectedChannel, installedChannel: installedChannel).release
        let retry = cached?.tag == defaults.string(forKey: Self.serverRetryReleaseKey) ? cached : nil
        let release = latest ?? retry
        guard let release, automaticallyChecks, supportsInAppInstallation,
              selectedChannel == installedChannel, release.channel == installedChannel,
              release.asset != nil, release.tag != defaults.string(forKey: Self.completedServerReleaseKey),
              release.version != skippedVersion, installation != .running else { return }
        if release.tag == defaults.string(forKey: Self.serverRetryReleaseKey),
           let retryAt = defaults.object(forKey: Self.serverRetryAtKey) as? Date, now() < retryAt { return }
        await activateServer(.download(release, automatic: true))
    }

    /// Cache the release and its verified archive metadata for this channel across restarts.
    private func remember(_ release: AppRelease) {
        defaults.set(release.tag, forKey: Self.knownReleaseTagKey)
        defaults.set(release.releaseURL.absoluteString, forKey: Self.knownReleaseURLKey)
        defaults.set(release.asset?.url.absoluteString, forKey: Self.knownAssetURLKey)
        defaults.set(release.asset?.sha256, forKey: Self.knownAssetSHAKey)
    }

    /// Clear the current channel’s cached release without changing another channel’s selection.
    private func forgetKnownRelease() {
        defaults.removeObject(forKey: Self.knownReleaseTagKey)
        defaults.removeObject(forKey: Self.knownReleaseURLKey)
        defaults.removeObject(forKey: Self.knownAssetURLKey)
        defaults.removeObject(forKey: Self.knownAssetSHAKey)
    }

    /// Rehydrate a remembered release only when its version and archive metadata are valid.
    private static func restoredStatus(
        currentVersion: String, defaults: UserDefaults, channel: UpdateCheck.Channel, installedChannel: UpdateCheck.Channel
    ) -> Status {
        guard let tag = defaults.string(forKey: knownReleaseTagKey),
              tag.hasSuffix("-beta") == (channel == .beta),
              let version = AppVersion(channel == .beta ? String(tag.dropLast(5)) : tag),
              let address = defaults.string(forKey: knownReleaseURLKey),
              let url = URL(string: address),
              let current = AppVersion(currentVersion),
              version > current || channel != installedChannel else { return .idle }
        let asset: AppRelease.Asset?
        let expected = "https://github.com/GordonBeeming/myterm/releases/download/\(tag)/myterm-\(version)-aarch64.dmg"
        if let address = defaults.string(forKey: knownAssetURLKey), address == expected,
           let download = URL(string: address), let digest = defaults.string(forKey: knownAssetSHAKey),
           digest.count == 64, digest.allSatisfy({ "0123456789abcdef".contains($0) }) {
            asset = .init(url: download, sha256: digest)
        } else { asset = nil }
        return .available(AppRelease(version: version, tag: tag, releaseURL: url, asset: asset))
    }

    private func startPolling() {
        poll.start(interval: Self.pollInterval) { [weak self] in
            await self?.checkIfDue()
        }
    }

    private func stopPolling() {
        poll.stop()
    }

    /// Prefer the embedded native helper for production bundles, then the owning Homebrew cask or release page.
    static func detectUpgradeRoute(
        bundleURL: URL = Bundle.main.bundleURL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> UpgradeRoute {
        if Bundle(url: bundleURL)?.bundleIdentifier == ApplicationUpdate.bundleIdentifier,
           fileExists(bundleURL.appendingPathComponent("Contents/MacOS/MyTermUpdateAgent").path) {
            return .native
        }
        // Homebrew moves the app into /Applications and keeps its bookkeeping in the Caskroom.
        // Both have to be true: a Caskroom entry alone could belong to a copy that was since
        // replaced by a manual download.
        guard bundleURL.standardizedFileURL.path == "/Applications/myterm.app" else { return .releasePage }
        let prefixes = ["/opt/homebrew", "/usr/local", "/home/linuxbrew/.linuxbrew"]
        guard let prefix = prefixes.first(where: { fileExists("\($0)/Caskroom/myterm") }) else { return .releasePage }
        return .homebrew(command: "\(prefix)/bin/brew upgrade --cask \(caskToken)")
    }
}

/// Owns the repeating timer outside the main actor, so it can still be torn down from `deinit`.
private final class PollTimer: @unchecked Sendable {
    private var timer: Timer?

    func start(interval: TimeInterval, tick: @escaping @Sendable () async -> Void) {
        stop()
        let timer = Timer(timeInterval: interval, repeats: true) { _ in
            Task { await tick() }
        }
        // Common mode, so the check still fires while a menu or resize tracking loop is running.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        // Timers must be invalidated on the thread that scheduled them.
        guard let timer else { return }
        DispatchQueue.main.async { timer.invalidate() }
    }
}

extension Bundle {
    var shortVersionString: String {
        object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// The installed channel is stamped into the bundle independently of the selected update feed.
    var releaseChannel: UpdateCheck.Channel {
        UpdateCheck.Channel(rawValue: object(forInfoDictionaryKey: "MyTermReleaseChannel") as? String ?? "stable") ?? .stable
    }

    var buildVersionString: String {
        object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }
}
