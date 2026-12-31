import AppKit
import CryptoKit
import Foundation
import MyTermCore
import MyTermPlatform
import MyTermUI
import Observation
import OSLog
import UniformTypeIdentifiers
import class SwiftUI.NSHostingView

enum TerminalSettingsScope: Equatable, Hashable, Sendable {
    case global
    case folder(WorkspaceFolderID)
    case workspace(WorkspaceID)
}

struct ActiveProcessClosePrompt: Equatable {
    let title: String
    let confirmButtonTitle: String
    let processNames: [String]
    var informativeText: String? = nil
    var hasUnverifiedTerminals = false
}

/// The configured opener as a shell script, and the file it reads as `$1`. A file's name can come
/// from an agent, so it is never part of the script's text.
struct TextFileOpenCommand: Equatable, Sendable {
    var script: String
    var path: String
}

typealias TextFileOpenCommandRunner = @MainActor (
    _ command: TextFileOpenCommand,
    _ environment: [String: String],
    _ currentDirectory: URL,
    _ completion: @escaping @Sendable (_ terminationStatus: Int32) -> Void
) throws -> Void

typealias TextFileOpenCommandAvailabilityChecker = @MainActor (_ executable: String) -> Bool
typealias ExternalFileOpener = @MainActor (_ url: URL) -> Bool
typealias ExternalWebOpener = @MainActor (_ url: URL, _ applicationURL: URL, _ activate: Bool) -> Bool
typealias CompanionHostFactory = @MainActor (
    _ model: AppModel,
    _ channel: MyTermChannel,
    _ storageNamespace: String
) -> CompanionHostModel

@MainActor
@Observable
final class AppModel {
    #if DEBUG && MYTERM_RUST_WORKSPACES && !MYTERM_ISOLATED_RUST_WORKSPACES
    private static let usesStandardDevelopmentWorkspaceProfile = true
    #else
    private static let usesStandardDevelopmentWorkspaceProfile = false
    #endif

    let channel: MyTermChannel
    let store: WorkspaceStore
    let browserSettings: BrowserSettingsStore
    let companionStorageNamespace: String

    let terminalEngine: (any TerminalEngine)?

    /// Answers for the server that launches shells, or nil when this build has no such server.
    var serverPermissionProbe: (any ServerPermissionProbing)? {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        (terminalEngine as? LocalRustWorkspaceTerminalEngine)?.permissionProbe
        #else
        nil
        #endif
    }
    private let terminalContinuityDirectory: URL
    private let startsTerminalProcesses: Bool
    let browserDataProfileResolver: BrowserDataProfileResolver
    private let browserSessionFactory: any BrowserSessionFactory
    private let browserLauncherURL: URL?
    private let terminalSnapshotDelayNanoseconds: UInt64
    private let confirmClosingActiveProcesses: @MainActor (ActiveProcessClosePrompt) -> Bool
    private let confirmNewTabLink: @MainActor (NewTabLinkPrompt) -> Bool
    private let textFileOpenCommandRunner: TextFileOpenCommandRunner
    private let textFileOpenCommandAvailabilityChecker: TextFileOpenCommandAvailabilityChecker
    private let externalFileOpener: ExternalFileOpener
    private let externalWebOpener: ExternalWebOpener
    /// How a conversation's files leave the app. Tests replace it.
    @ObservationIgnored var conversationFiles = ConversationFileOpener.system
    /// The conversation file Quick Look is showing.
    /// A clicked link MyTerm will not follow, offered for copying.
    var refusedConversationLink: URL?
    @ObservationIgnored private let makeCompanionHost: CompanionHostFactory
    private(set) var terminalSessions: [TerminalSessionID: any TerminalProcessSession] = [:]
    // Runtime callbacks can be rebound when a pane moves, but the initial dispatch still belongs to its terminal.
    @ObservationIgnored var pendingInitialAgentResumes: [TerminalSessionID: AgentSessionHandle] = [:]
    private var rustTerminalsStopping: Set<TerminalSessionID> = []
    private(set) var browserControllers: [BrowserSessionID: BrowserSessionController] = [:]
    var browserAddressFocusRequest: BrowserAddressFocusRequest?
    var browserFindRequest: BrowserFindRequest?
    /// Bumped by every find command aimed at a browser, so a find that was started and then had
    /// to wait, such as a jump from the palette reading the page, can tell a newer one came first.
    @ObservationIgnored var browserFindGenerations: [BrowserSessionID: UInt64] = [:]
    /// What each tab's agent is doing. A tab with nothing to say is simply absent.
    /// Runtime only: an indicator that survived a relaunch would point at work the user has moved on from.
    var agentAttention: [TabID: AgentActivity] = [:] {
        didSet {
            func blocks(_ activity: AgentActivity?) -> Bool { activity == .working || activity == .awaitingInput }
            if agentAttention.contains(where: { blocks($0.value) && !blocks(oldValue[$0.key]) }) {
                noteLegacyRestartBlocker()
            }
        }
    }
    /// When something last started to hold a restart up: an agent becoming busy, or a pane starting
    /// to connect. Samples can miss a busy moment that falls between them, this cannot.
    private(set) var legacyRestartBlockerChangedAt: ContinuousClock.Instant?

    private func noteLegacyRestartBlocker() {
        legacyRestartBlockerChangedAt = .now
    }
    /// Tabs whose finished turn the workspace row has already shown. The tab keeps its own marker;
    /// only the row stops counting it.
    var rowAcknowledgedFinishedTabs: Set<TabID> = []
    /// The line a program last reported about its work through OSC 7501, for each tab.
    /// Runtime only, for the same reason as `agentAttention`.
    var agentStatusLines: [TabID: String] = [:]
    /// What each tab's agent last reported, from hooks or OSC 7501, before reading quietens it.
    /// OSC 7501 reports correct the tab only when they disagree with this.
    var agentLastReportedActivity: [TabID: AgentActivity] = [:]
    /// Tabs whose last state an OSC 7501 report filed before any hook said the same. The hook
    /// that follows still records its session, but files no second notification.
    var agentActivityFiledByStatus: Set<TabID> = []
    /// When each tab's agent last changed state. Runtime only.
    var agentLastChangeDates: [TabID: Date] = [:]
    /// When each tab's agent last spoke through a hook. Reports replayed from a saved screen do not
    /// count, so a restart can tell an agent that came back from one that was only here before.
    @ObservationIgnored var agentHookReportDates: [TabID: Date] = [:]
    /// The shell each tab's agent last reported from.
    @ObservationIgnored var agentShells: [TabID: pid_t] = [:]
    /// Overrides whether the restart window is on screen, for tests.
    @ObservationIgnored var isRestartWindowVisible: (@MainActor () -> Bool)?
    /// Tabs that have an agent in them, by agent name, as the hooks last reported.
    /// Runtime only: it says what is running now, which is the one thing a saved handle cannot say.
    var liveAgentTabs: [TabID: String] = [:]
    var foregroundAgentTabs: [TabID: AgentIdentity] = [:]
    /// The account each tab's Claude Code is signed in as, while it runs. Runtime only, like
    /// `liveAgentTabs`.
    var claudeAccountTabs: [TabID: ClaudeAccount] = [:]
    /// The conversation each entry in `claudeAccountTabs` was read for, so another conversation
    /// in the same tab never inherits it.
    @ObservationIgnored var claudeAccountSessionIDs: [TabID: String] = [:]
    /// Profiles already read, by profile file path, with the file date they were read at.
    @ObservationIgnored var claudeAccountProfiles: [String: (modified: Date?, account: ClaudeAccount)] = [:]
    @ObservationIgnored var claudeAccountHome = FileManager.default.homeDirectoryForCurrentUser
    var nativeAgentReportFilters: [TabID: AgentReportFilter] = [:]
    var nativeAgentLastActivityReports: [TabID: AgentActivityReport] = [:]
    /// The conversations each tab has left this run, by session id: ended by their own SessionEnd,
    /// replaced by another conversation, or taken away with a killed agent. Hooks report late, and
    /// a report about one of these is about a conversation the pane is no longer in.
    /// Runtime only, like `liveAgentTabs`: a relaunch starts with nothing left behind.
    var retiredAgentSessions: [TabID: Set<String>] = [:]
    /// One per agent run the pane has seen start, so the terminal's server can tell a run it has
    /// already finished from the person starting the same conversation again.
    var agentRunIDs: [TabID: String] = [:]
    let agentNotifications: AgentNotificationSettings
    /// Whether MyTerm is the app the user is looking at. Injected so tests can be either.
    let isApplicationActive: @MainActor () -> Bool
    @ObservationIgnored private let makeAgentNotificationPoster: @MainActor () -> any AgentNotificationPosting
    @ObservationIgnored private var createdAgentNotificationPoster: (any AgentNotificationPosting)?
    /// Whether each conversation had been given up on when last seen.
    @ObservationIgnored var conversationResumeFailures: [String: Bool] = [:]

    /// Built the first time something needs it. Opening Notification Centre is a side effect worth
    /// avoiding in a process that never posts anything, a test run above all.
    var agentNotificationPoster: any AgentNotificationPosting {
        if let createdAgentNotificationPoster { return createdAgentNotificationPoster }
        let poster = makeAgentNotificationPoster()
        poster.openTab = { [weak self] workspaceID, tabID in
            self?.revealTab(tabID, in: workspaceID)
        }
        poster.openRestartResult = { [weak self] in self?.presentRestartResult() }
        poster.openConversation = { [weak self] id in
            Task { await self?.openNotifiedConversation(id) }
        }
        createdAgentNotificationPoster = poster
        return poster
    }

    /// Called once at launch. A banner clicked while MyTerm was in the background needs the
    /// delegate to already be in place, so the poster is built ahead of the first post.
    func startAgentNotifications() {
        guard agentNotifications.isEnabled else { return }
        _ = agentNotificationPoster
    }

    func startCompanionHostIfEnabled() {
        companionHost.startIfEnabled()
    }

    /// The agents that finished, or asked a question, while the user was looking somewhere else,
    /// and the history of what they did before. Saved beside the workspace state; what comes back
    /// after a relaunch comes back read, because the agents it pointed at went with the processes.
    var agentInbox = AgentNotificationInbox() {
        // Every tab switch reads the tab it lands on, which is a mutating call whether or not the
        // tab had anything waiting. Only a real change is worth a file write on the main thread.
        didSet { if oldValue != agentInbox { persistAgentInbox() } }
    }
    /// Where the history lives between launches, beside the workspace state.
    @ObservationIgnored let agentInboxURL: URL
    /// Whether the notifications popover is open. The toolbar bell and the menu command share it.
    var isAgentNotificationsPresented = false
    /// Whether the jump palette is open. Its text, rows and selection live in `jumpPalette`.
    var isJumpPalettePresented = false
    @ObservationIgnored let jumpPalette = JumpPaletteModel()
    var recentSessionTabIDs: [TabID] = []
    private(set) var lastFocusedTerminalTabs: [WorkspaceID: TabID] = [:]
    @ObservationIgnored private let terminalStatusFocusURL: URL
    @ObservationIgnored private var terminalActivity = TerminalActivity()
    @ObservationIgnored private let terminalActivityURL: URL
    var isSessionInboxPresented = false
    /// The sidebar shows the inbox in place of the workspace list.
    var isSidebarInboxShown = false
    var isTerminalSnippetsPresented = false {
        didSet {
            if isTerminalSnippetsPresented && !oldValue {
                terminalSnippetDestination = TerminalSnippetDestination(model: self)
            }
        }
    }
    private(set) var terminalSnippetDestination: TerminalSnippetDestination?
    var terminalSnippetStore = DesktopTerminalSnippetStore.shared
    var paneTabDragSession: PaneTabDragSession?
    var paneTabDragRegistrations: [TabGroupID: PaneTabDragRegistration] = [:]
    var nextBrowserAddressFocusToken: UInt64 = 0
    var nextBrowserFindToken: UInt64 = 0
    @ObservationIgnored private var terminalSnapshotTasks: [TerminalSessionID: Task<Void, Never>] = [:]
    var errorDescription: String?
    /// A terminal's own problem, shown on its pane rather than over whichever workspace is open.
    private(set) var terminalNotices: [TerminalSessionID: TerminalPaneNotice] = [:]
    /// How long a pane may be reconnecting before it says so. A restart brings panes back within
    /// moments, and a notice that appears and vanishes reads as a fault.
    var reconnectNoticeDelay: Duration = .seconds(5)
    private var reconnectNoticeTasks: [TerminalSessionID: Task<Void, Never>] = [:]
    var isSystemPoweringOff = false
    @ObservationIgnored var powerOffResetTask: Task<Void, Never>?
    /// Panes whose shell was stopped rather than exiting. Their conversations wait for the next
    /// launch, so the idle-pane cleanup on quit must not read the dead shell as a finished agent.
    @ObservationIgnored var stoppedShellSessions: Set<TerminalSessionID> = []
    // Derived fresh from the store's load report on every launch, so clearing it only hides the
    // banner for this session — a later repair surfaces a new notice.
    private(set) var recoveryNotice: WorkspaceRecoveryNotice?
    var isSidebarVisible = true
    var workspaceBeingRenamedID: WorkspaceID?
    var workspaceRenameDraft = ""
    var workspaceEmojiBeingEditedID: WorkspaceID?
    var workspaceEmojiDraft = ""
    private(set) var recentWorkspaceEmojis: [String] = []
    private var maximizedTabGroupsByWorkspace: [WorkspaceID: TabGroupID] = [:]
    var maximizedTabGroupID: TabGroupID? {
        get {
            guard let groupID = maximizedTabGroupsByWorkspace[store.selectedWorkspaceID],
                  selectedWorkspace.group(id: groupID) != nil else { return nil }
            return groupID
        }
        set { maximizedTabGroupsByWorkspace[store.selectedWorkspaceID] = newValue }
    }
    var folderBeingRenamedID: WorkspaceFolderID?
    var folderRenameDraft = ""
    var tabBeingRenamedID: TabID?
    private var tabBeingRenamedGroupID: TabGroupID?
    var tabRenameDraft = ""
    var isCreatingFolder = false
    var newFolderDraft = ""
    var settingsScope = TerminalSettingsScope.global
    private(set) var stateVersion = 0
    @ObservationIgnored var companionConversationTabs: [CompanionConversationTab] = []
    @ObservationIgnored var updateWindow: NSWindow?
    @ObservationIgnored var updateRestartTask: Task<Void, Never>?
    var waitsToRestartAfterUpdate = false
    var isRestartingAfterUpdate = false
    var updateRestartError: String?

    /// Closed tabs and workspaces, newest last, that Undo can bring back. Mirrors the entries in
    /// `closeUndoManager` so menus can observe what the next Undo would reopen. Written only by
    /// `rememberClosed` and the reopen it registers.
    var reopenableClosedItems: [ClosedItem] = []

    /// Answers Edit > Undo while a terminal pane has keyboard focus. Every close registers here; a
    /// reopen registers nothing, so Redo never closes a tab again behind the user's back.
    let closeUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.levelsOfUndo = AppModel.reopenableClosedItemLimit
        manager.groupsByEvent = false
        return manager
    }()
    let updates: UpdateController
    @ObservationIgnored lazy var companionHost = makeCompanionHost(
        self,
        channel,
        companionStorageNamespace
    )

    /// Load workspace state and restore runtime objects; abandon queued persistence if initialization fails.
    init(
        channel: MyTermChannel = .active,
        applicationSupportDirectory: URL? = nil,
        terminalEngine: (any TerminalEngine)? = SwiftTermTerminalEngine(),
        startsTerminalProcesses: Bool = true,
        browserSettings: BrowserSettingsStore? = nil,
        browserSessionFactory: any BrowserSessionFactory = WebKitBrowserSessionFactory(
            reservedChords: MyTermCommandShortcuts.allReserved
        ),
        browserLauncherURL: URL? = MyTermBrowserLauncher.executableURL(),
        terminalSnapshotDelayNanoseconds: UInt64 = 30_000_000_000,
        confirmClosingActiveProcesses: @escaping @MainActor (ActiveProcessClosePrompt) -> Bool = AppModel.presentActiveProcessClosePrompt,
        confirmNewTabLink: @escaping @MainActor (NewTabLinkPrompt) -> Bool = AppModel.presentNewTabLinkPrompt,
        textFileOpenCommandRunner: @escaping TextFileOpenCommandRunner = AppModel.runTextFileOpenCommand,
        textFileOpenCommandAvailabilityChecker: @escaping TextFileOpenCommandAvailabilityChecker = AppModel.isExecutableAvailable,
        externalFileOpener: @escaping ExternalFileOpener = AppModel.openExternally,
        externalWebOpener: @escaping ExternalWebOpener = AppModel.openInBrowserApplication,
        updates: UpdateController? = nil,
        conversationServer: (any ConversationServer)? = nil,
        agentNotifications: AgentNotificationSettings? = nil,
        makeAgentNotificationPoster: @escaping @MainActor () -> any AgentNotificationPosting = { AgentNotificationPosterFactory.make() },
        isApplicationActive: @escaping @MainActor () -> Bool = { NSApp?.isActive ?? false },
        makeCompanionHost: @escaping CompanionHostFactory = { model, channel, namespace in
            let defaults = ProcessInfo.processInfo.environment["MYTERM_USER_DEFAULTS_SUITE"]
                .flatMap(UserDefaults.init(suiteName:)) ?? .standard
            return CompanionHostModel(appModel: model, channel: channel, storageNamespace: namespace, defaults: defaults)
        }
    ) throws {
        self.channel = channel
        let supportDirectory = try applicationSupportDirectory ?? Self.applicationSupportDirectory()
        companionStorageNamespace = Data(
            SHA256.hash(data: Data(supportDirectory.standardizedFileURL.path.utf8))
        ).base64EncodedString()
        let persistenceURL = channel.persistenceURL(applicationSupportDirectory: supportDirectory)
        terminalContinuityDirectory = persistenceURL.deletingLastPathComponent()
        let continuityDirectory = terminalContinuityDirectory
        let imageFiles = ConversationImageFiles(directory: continuityDirectory.appending(
            path: "conversation-images", directoryHint: .isDirectory))
        conversationImageFiles = imageFiles
        DispatchQueue.global(qos: .utility).async {
            imageFiles.prune()
            PersistentTerminalRuntime.pruneUnusedHelperCopies(directory: continuityDirectory)
        }
        let loadedStore = try WorkspaceStore(persistenceURL: persistenceURL)
        store = loadedStore
        conversations = ConversationCoordinator(
            server: conversationServer,
            memory: ConversationMemoryStore(url: continuityDirectory.appending(
                path: "conversation-picks.json", directoryHint: .notDirectory)))
        let focusURL = continuityDirectory.appending(path: "workspace-terminal-focus.json", directoryHint: .notDirectory)
        terminalStatusFocusURL = focusURL
        if FileManager.default.fileExists(atPath: focusURL.path) {
            do {
                let data = try Data(contentsOf: focusURL)
                let savedTabs = try JSONDecoder().decode([WorkspaceID: TabID].self, from: data)
                let workspacesByID = Dictionary(uniqueKeysWithValues: loadedStore.workspaces.map { ($0.id, $0) })
                lastFocusedTerminalTabs = savedTabs.filter { workspaceID, tabID in
                    workspacesByID[workspaceID]?.allTabs.contains { $0.id == tabID && $0.terminalSession != nil } == true
                }
            } catch {
                Logger(subsystem: "com.gordonbeeming.myterm", category: "workspace-focus")
                    .notice("Could not read the remembered terminal selection: \(error.localizedDescription, privacy: .private)")
            }
        }
        let activityURL = continuityDirectory.appending(path: "terminal-activity.json", directoryHint: .notDirectory)
        terminalActivityURL = activityURL
        if FileManager.default.fileExists(atPath: activityURL.path) {
            do {
                var saved = try JSONDecoder().decode(TerminalActivity.self, from: Data(contentsOf: activityURL))
                saved.retain(only: Set(loadedStore.workspaces.flatMap(\.terminalSessions).map(\.id)))
                terminalActivity = saved
            } catch {
                Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-activity")
                    .notice("Could not read when terminals were last used: \(error.localizedDescription, privacy: .private)")
            }
        }
        var completedInitialization = false
        defer { if !completedInitialization { loadedStore.abandonPersistence() } }
        agentInboxURL = persistenceURL.deletingLastPathComponent()
            .appending(path: "agent-notifications.json", directoryHint: .notDirectory)
        var savedInbox = Self.loadAgentInbox(from: agentInboxURL)
        savedInbox.markAllRead()
        agentInbox = savedInbox
        recoveryNotice = WorkspaceRecoveryNotice(loadReport: store.loadReport)
        self.browserSettings = browserSettings ?? BrowserSettingsStore(channel: channel)
        recentWorkspaceEmojis = self.browserSettings.recentWorkspaceEmojis
        self.terminalEngine = terminalEngine
        self.startsTerminalProcesses = startsTerminalProcesses
        self.browserSessionFactory = browserSessionFactory
        self.browserLauncherURL = browserLauncherURL
        self.terminalSnapshotDelayNanoseconds = terminalSnapshotDelayNanoseconds
        self.confirmClosingActiveProcesses = confirmClosingActiveProcesses
        self.confirmNewTabLink = confirmNewTabLink
        self.textFileOpenCommandRunner = textFileOpenCommandRunner
        self.textFileOpenCommandAvailabilityChecker = textFileOpenCommandAvailabilityChecker
        self.externalFileOpener = externalFileOpener
        self.externalWebOpener = externalWebOpener
        self.agentNotifications = agentNotifications ?? AgentNotificationSettings(channel: channel)
        self.makeAgentNotificationPoster = makeAgentNotificationPoster
        self.isApplicationActive = isApplicationActive
        self.makeCompanionHost = makeCompanionHost
        let isolatedBrowserProfile: String?
        #if DEBUG || MYTERM_RUST_RELEASE_REHEARSAL
        isolatedBrowserProfile = !Self.usesStandardDevelopmentWorkspaceProfile && terminalEngine is LocalRustWorkspaceTerminalEngine
            ? companionStorageNamespace : nil
        #else
        isolatedBrowserProfile = nil
        #endif
        browserDataProfileResolver = BrowserDataProfileResolver(channel: channel, isolatedProfile: isolatedBrowserProfile)
        self.updates = updates ?? UpdateController(channel: channel, configurationDirectory: terminalContinuityDirectory)
        if browserLauncherURL == nil {
            // Without the launcher every pane starts with an empty MyTerm environment, so BROWSER,
            // the open shim and the zsh chain are all absent and web links leave for the system
            // browser. That looks exactly like the routing bug it replaced, so it has to say so
            // rather than fail quietly.
            Logger(subsystem: "com.gordonbeeming.myterm", category: "web-links").error(
                "No browser launcher in the app bundle. Web links will not return to MyTerm."
            )
        }
        if let recoveryNotice {
            let logger = Logger(subsystem: "com.gordonbeeming.myterm", category: "workspace-recovery")
            logger.notice(
                "Workspace state repaired: identifiers=\(recoveryNotice.identifierRepairCount, privacy: .public), structure=\(recoveryNotice.structuralRepairCount, privacy: .public), dropped=\(recoveryNotice.droppedElementCount, privacy: .public), migrated=\(recoveryNotice.didMigrate, privacy: .public), backups=\(recoveryNotice.backupURLs.count, privacy: .public)"
            )
            // A version-1 source that also needs a repair writes two backups of the same bytes, so
            // one succeeding leaves the other's failure as a redundant copy, not a lost original.
            // The level and wording below follow that split, the same way the banner text does.
            for failure in recoveryNotice.backupFailureDescriptions {
                if recoveryNotice.preservedNothing {
                    logger.error("Workspace state repaired without a backup: \(failure, privacy: .public)")
                } else {
                    logger.notice("Workspace state backed up, but a second copy failed: \(failure, privacy: .public)")
                }
            }
        }
        try migrateLegacySettings()
        try migratePowerShellTextPatterns()
        try migrateLegacyBrowserDataProfiles()
        restoreRuntimeObjects()
        if let sessionID = selectedTab?.terminalSession?.id {
            terminalSessions[sessionID]?.focus()
        }
        // A mutation no longer writes the file itself; the write lands on the next run loop turn,
        // so this is the only place a failed write can reach the banner.
        store.onPersistenceFailure = { [weak self] error in
            self?.present(error)
        }
        completedInitialization = true
        if let failure = conversations.memory.loadFailure {
            ConversationCoordinator.log("Could not read the remembered conversation picks: \(failure.localizedDescription)")
        }
        startConversationsIfNeeded()
        #if DEBUG
        openConversationFixtureIfRequested()
        #endif
    }

    let conversationImageFiles: ConversationImageFiles
    let conversations: ConversationCoordinator
    @ObservationIgnored weak var observedConversationSession: ConversationSession?
    @ObservationIgnored var conversationStartup: Task<Void, Never>?

    var workspaces: [Workspace] {
        _ = stateVersion
        return store.workspaces
    }

    var folders: [WorkspaceFolder] {
        _ = stateVersion
        return store.folders
    }

    var selectedWorkspace: Workspace {
        _ = stateVersion
        return store.selectedWorkspace
    }

    var maximizedTabGroup: TabGroup? {
        guard let maximizedTabGroupID else { return nil }
        return selectedWorkspace.group(id: maximizedTabGroupID)
    }

    var paneFullScreenCommandTitle: String {
        maximizedTabGroup == nil ? "Make Pane Full Screen" : "Exit Pane Full Screen"
    }

    var selectedTab: Tab? {
        selectedWorkspace.selectedTab
    }

    var selectedTabGroup: TabGroup? {
        selectedWorkspace.focusedTabGroup
    }

    var selectedWorkspaceSettings: TerminalPreferences {
        resolvedSettings(for: .workspace(store.selectedWorkspaceID)) ?? store.globalSettings
    }

    func resolvedSettings(for scope: TerminalSettingsScope) -> TerminalPreferences? {
        _ = stateVersion
        switch scope {
        case .global:
            return store.globalSettings
        case .folder(let folderID):
            guard let folder = store.folders.first(where: { $0.id == folderID }) else { return nil }
            return (folder.settingsOverrides ?? TerminalPreferencesOverrides()).applying(to: store.globalSettings)
        case .workspace(let workspaceID):
            return try? store.resolvedSettings(for: workspaceID)
        }
    }

    func settingsOverrides(for scope: TerminalSettingsScope) -> TerminalPreferencesOverrides? {
        _ = stateVersion
        switch scope {
        case .global:
            return nil
        case .folder(let folderID):
            return store.folders.first(where: { $0.id == folderID })?.settingsOverrides
        case .workspace(let workspaceID):
            return store.workspaces.first(where: { $0.id == workspaceID })?.settingsOverrides
        }
    }

    func inheritedSettings(for scope: TerminalSettingsScope) -> TerminalPreferences? {
        _ = stateVersion
        switch scope {
        case .global:
            return nil
        case .folder:
            return store.globalSettings
        case .workspace(let workspaceID):
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else { return nil }
            guard let folderID = workspace.folderID,
                  let folder = store.folders.first(where: { $0.id == folderID }) else {
                return store.globalSettings
            }
            return (folder.settingsOverrides ?? TerminalPreferencesOverrides()).applying(to: store.globalSettings)
        }
    }

    func updateGlobalSettings(_ update: @escaping (inout TerminalPreferences) -> Void) {
        perform {
            try store.updateGlobalSettings(update)
            applyResolvedRuntimeSettings(to: Set(store.workspaces.map(\.id)))
        }
    }

    func prepareSettings(for scope: TerminalSettingsScope) {
        settingsScope = scope
    }

    func updateFolderSettings(
        _ folderID: WorkspaceFolderID,
        _ update: @escaping (inout TerminalPreferencesOverrides) -> Void
    ) {
        perform {
            try store.updateFolderSettings(folderID, update)
            applyResolvedRuntimeSettings(to: workspaceIDs(in: folderID))
        }
    }

    func updateWorkspaceSettings(
        _ workspaceID: WorkspaceID,
        _ update: @escaping (inout TerminalPreferencesOverrides) -> Void
    ) {
        perform {
            try store.updateWorkspaceSettings(workspaceID, update)
            applyResolvedRuntimeSettings(to: [workspaceID])
        }
    }

    func adjustSelectedWorkspaceFontSize(by delta: Double) {
        guard delta.isFinite else { return }
        perform {
            let workspaceID = store.selectedWorkspaceID
            let currentSettings = try store.resolvedSettings(for: workspaceID)
            let range = TerminalPreferences.fontSizeRange
            let fontSize = min(max(currentSettings.fontSize + delta, range.lowerBound), range.upperBound)
            try store.updateWorkspaceSettings(workspaceID) { $0.fontSize = fontSize }
            applyResolvedRuntimeSettings(to: [workspaceID])
        }
    }

    func setSetting<Value>(
        _ value: Value,
        at scope: TerminalSettingsScope,
        global globalKeyPath: WritableKeyPath<TerminalPreferences, Value>,
        override overrideKeyPath: WritableKeyPath<TerminalPreferencesOverrides, Value?>
    ) {
        switch scope {
        case .global:
            updateGlobalSettings { $0[keyPath: globalKeyPath] = value }
        case .folder(let folderID):
            updateFolderSettings(folderID) { $0[keyPath: overrideKeyPath] = value }
        case .workspace(let workspaceID):
            updateWorkspaceSettings(workspaceID) { $0[keyPath: overrideKeyPath] = value }
        }
    }

    func clearSettingOverride<Value>(
        at scope: TerminalSettingsScope,
        _ keyPath: WritableKeyPath<TerminalPreferencesOverrides, Value?>
    ) {
        switch scope {
        case .global:
            return
        case .folder(let folderID):
            perform {
                try store.clearFolderSettingsOverride(folderID, keyPath)
                applyResolvedRuntimeSettings(to: workspaceIDs(in: folderID))
            }
        case .workspace(let workspaceID):
            perform {
                try store.clearWorkspaceSettingsOverride(workspaceID, keyPath)
                applyResolvedRuntimeSettings(to: [workspaceID])
            }
        }
    }

    #if MYTERM_RUST_RELEASE_REHEARSAL
    var browserContextArtifactDirectory: URL {
        terminalContinuityDirectory.appending(path: "browser-context", directoryHint: .isDirectory)
    }
    #endif

    var companionWorkerAuthorityDirectory: URL {
        terminalContinuityDirectory.appending(path: "companion-worker-authority", directoryHint: .isDirectory)
    }

    var companionDiagnosticsDirectory: URL {
        terminalContinuityDirectory.appending(path: "companion-diagnostics", directoryHint: .isDirectory)
    }

    static func applicationSupportDirectory(
        fileManager: FileManager = .default,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> URL {
        if let override = environment["MYTERM_APPLICATION_SUPPORT_DIRECTORY"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        }
        guard let directory = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw AppModelError.applicationSupportUnavailable
        }
        return directory
    }

    func createWorkspace(in folderID: WorkspaceFolderID? = nil) {
        cancelPaneTabDrag()
        perform {
            let inheritedActiveDirectory = activeTerminalDirectory(in: selectedWorkspace)
            let targetFolderID = folderID ?? selectedWorkspace.folderID
            let workspaceID = try store.createWorkspace(
                title: nextWorkspaceTitle(),
                folderID: targetFolderID
            )
            exitPaneFullScreen()
            guard let createdWorkspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            let workingDirectory = try newSessionWorkingDirectory(
                for: workspaceID,
                activePaneFallback: inheritedActiveDirectory
            )
            let settings = try store.resolvedSettings(for: workspaceID)
            if let content = try newPaneTabContent(
                settings.newWorkspaceContent, settings: settings, workspace: createdWorkspace,
                directory: workingDirectory, conversationBaseFolder: { workingDirectory }
            ) {
                let groupID = createdWorkspace.focusedTabGroupID
                let placeholderID = createdWorkspace.selectedTab?.id
                _ = try store.addTab(to: workspaceID, tabGroupID: groupID, content: content)
                if let placeholderID {
                    _ = try store.closeTab(workspaceID: workspaceID, tabGroupID: groupID, tabID: placeholderID)
                }
            }
            guard let populated = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            for group in populated.orderedGroups {
                for tab in group.tabs {
                    guard case .terminal(let session) = tab.content,
                          session.workingDirectory == nil else { continue }
                    try store.updateTerminalWorkingDirectory(
                        workspaceID: workspaceID,
                        tabGroupID: group.id,
                        tabID: tab.id,
                        workingDirectory: workingDirectory
                    )
                }
            }
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            restoreRuntimeObjects(in: workspace)
            if let tab = workspace.selectedTab, tab.browserSession != nil {
                focusContent(of: tab)
            } else if let sessionID = workspace.selectedTab?.terminalSession?.id {
                terminalSessions[sessionID]?.focus()
            }
        }
    }

    func renameWorkspace(_ workspaceID: WorkspaceID, title: String) {
        perform {
            let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedTitle.isEmpty else { return }
            try store.renameWorkspace(workspaceID, title: trimmedTitle)
        }
    }

    func beginRenamingSelectedWorkspace() {
        beginRenamingWorkspace(store.selectedWorkspaceID)
    }

    func beginRenamingWorkspace(_ workspaceID: WorkspaceID) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        workspaceRenameDraft = workspace.title
        workspaceBeingRenamedID = workspaceID
    }

    func commitWorkspaceRename() {
        guard let workspaceID = workspaceBeingRenamedID else { return }
        renameWorkspace(workspaceID, title: workspaceRenameDraft)
        workspaceBeingRenamedID = nil
    }

    func beginEditingWorkspaceEmoji(_ workspaceID: WorkspaceID) {
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) else { return }
        workspaceEmojiDraft = workspace.emoji ?? ""
        workspaceEmojiBeingEditedID = workspaceID
    }

    func commitWorkspaceEmoji() {
        guard let workspaceID = workspaceEmojiBeingEditedID else { return }
        setWorkspaceEmoji(workspaceID, emoji: workspaceEmojiDraft)
        workspaceEmojiBeingEditedID = nil
    }

    func setWorkspaceEmoji(_ workspaceID: WorkspaceID, emoji: String?) {
        perform {
            let trimmed = emoji?.trimmingCharacters(in: .whitespacesAndNewlines)
            try store.setWorkspaceEmoji(workspaceID, emoji: trimmed)
            browserSettings.recordWorkspaceEmoji(trimmed)
            recentWorkspaceEmojis = browserSettings.recentWorkspaceEmojis
        }
    }

    func toggleFocusedPaneFullScreen() {
        guard maximizedTabGroup == nil else {
            exitPaneFullScreen()
            return
        }
        let focusedTabGroupID = selectedWorkspace.focusedTabGroupID
        maximizedTabGroupID = focusedTabGroupID
    }

    /// Leaving full screen brings the other panes back on screen, which is as much reaching their
    /// selected tabs as clicking them. Safe to call when nothing is full screen.
    private func exitPaneFullScreen() {
        guard maximizedTabGroupID != nil else { return }
        maximizedTabGroupID = nil
        markVisibleTabsAsRead()
    }

    func beginRenamingSelectedTab() {
        guard let group = selectedWorkspace.focusedTabGroup else { return }
        beginRenamingTab(group.selectedTabID, in: group.id)
    }

    func beginRenamingTab(_ tabID: TabID) {
        guard let groupID = selectedWorkspace.groupID(containing: tabID) else { return }
        beginRenamingTab(tabID, in: groupID)
    }

    func beginRenamingTab(_ tabID: TabID, in tabGroupID: TabGroupID) {
        guard let tab = tab(
            workspaceID: store.selectedWorkspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        ) else { return }
        tabRenameDraft = tab.customTitle ?? defaultTitle(for: tab)
        tabBeingRenamedID = tabID
        tabBeingRenamedGroupID = tabGroupID
    }

    func commitTabRename() {
        guard let tabID = tabBeingRenamedID,
              let tabGroupID = tabBeingRenamedGroupID else { return }
        renameTab(tabID, in: tabGroupID, title: tabRenameDraft)
        tabBeingRenamedID = nil
        tabBeingRenamedGroupID = nil
    }

    func cancelTabRename() {
        tabBeingRenamedID = nil
        tabBeingRenamedGroupID = nil
    }

    func renameTab(_ tabID: TabID, title: String?) {
        guard let tabGroupID = selectedWorkspace.groupID(containing: tabID) else {
            errorDescription = AppModelError.tabUnavailable(tabID).localizedDescription
            return
        }
        renameTab(tabID, in: tabGroupID, title: title)
    }

    func renameTab(_ tabID: TabID, in tabGroupID: TabGroupID, title: String?) {
        perform {
            try store.renameTab(
                workspaceID: store.selectedWorkspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                customTitle: title
            )
        }
    }

    func beginImportingWorkspaces() {
        let panel = NSOpenPanel()
        panel.title = "Import Workspaces"
        panel.message = "Choose a workspace import file."
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let summary = importWorkspaces(from: url) else { return }
        presentImportSummary(summary)
    }

    @discardableResult
    func importWorkspaces(from url: URL) -> WorkspaceImportSummary? {
        cancelPaneTabDrag()
        var summary: WorkspaceImportSummary?
        perform {
            let data = try Data(contentsOf: url)
            let result = try store.importWorkspaces(fromJSON: data)
            summary = result
            exitPaneFullScreen()
            pendingStartupCommands.merge(result.startupCommands) { _, new in new }
            // Imported workspaces have no running processes yet. Selecting one restores them, but
            // the import selects a workspace itself, so start the selected one here.
            if let workspace = store.workspaces.first(where: { $0.id == store.selectedWorkspaceID }) {
                restoreRuntimeObjects(in: workspace)
                restoreFocusedPane(in: workspace.id)
            }
        }
        return summary
    }

    private func presentImportSummary(_ summary: WorkspaceImportSummary) {
        let alert = NSAlert()
        alert.alertStyle = summary.warnings.isEmpty ? .informational : .warning
        alert.messageText = "Imported \(summary.importedWorkspaceCount) workspace\(summary.importedWorkspaceCount == 1 ? "" : "s")"

        var lines: [String] = []
        lines.append("\(summary.importedTabCount) tab\(summary.importedTabCount == 1 ? "" : "s") added.")
        if summary.createdFolderCount > 0 {
            lines.append("\(summary.createdFolderCount) folder\(summary.createdFolderCount == 1 ? "" : "s") created.")
        }
        if summary.reusedFolderCount > 0 {
            lines.append("\(summary.reusedFolderCount) existing folder\(summary.reusedFolderCount == 1 ? "" : "s") reused.")
        }
        if !summary.startupCommands.isEmpty {
            lines.append("\(summary.startupCommands.count) tab\(summary.startupCommands.count == 1 ? "" : "s") will run a startup command.")
        }
        lines.append(contentsOf: summary.warnings)
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    /// Menu-driven check. Automatic checks stay silent and speak through the sidebar badge only;
    /// a check the user asked for always answers, including when there is nothing to report.
    func checkForUpdates() {
        Task { @MainActor in
            if let updateWindow {
                updateWindow.makeKeyAndOrderFront(nil)
                await updates.check()
                return
            }
            if updates.restartReport != nil {
                presentUpdateDialog()
                await updates.check()
                return
            }
            switch await updates.check() {
            case .available(let release): presentUpdateAvailable(release)
            case .upToDate(let version):
                if updates.canRetryServerUpdate { presentUpdateDialog() }
                else { presentUpToDate(version) }
            case .failed(let reason): errorDescription = reason
            case .idle, .checking: break
            }
        }
    }

    private var isMovingLegacyTerminal = false
    @ObservationIgnored private var automaticLegacyMoves: [TabID: AutomaticLegacyMove] = [:]
    @ObservationIgnored private var legacyAgentTurns: [TabID: LegacyAgentTurn] = [:]

    struct LegacyAgentTurn {
        let agent: String
        let conversation: String
        let turnID: String?
        let inputRevision: UInt64
        let startedAt: Double

        init?(starting report: AgentActivityReport, submission: (revision: UInt64, time: Double)?,
              inputRevision: UInt64) {
            // An idle report alone cannot tell us whether the prompt contains a draft.
            guard report.activity == .working, report.beginsTurn, !report.isStatusSnapshot,
                  let conversation = report.sessionID,
                  let submission, submission.revision == inputRevision,
                  let startedAt = report.capturedAt, startedAt >= submission.time else { return nil }
            agent = report.agent
            self.conversation = conversation
            turnID = report.turnID
            self.inputRevision = inputRevision
            self.startedAt = startedAt
        }

        func matchesCompletion(_ report: AgentActivityReport) -> Bool {
            report.activity == .finished && !report.isStatusSnapshot
                && report.agent == agent && report.sessionID == conversation
                && (turnID == nil || turnID == report.turnID)
                && report.capturedAt.map { $0 >= startedAt } == true
        }
    }

    private struct AutomaticLegacyMove {
        let token: UUID
        let task: Task<Void, Never>
    }

    enum LegacyMoveTarget: Equatable {
        case shell
        case agent(name: String, conversation: String)

        var agentName: String? {
            guard case .agent(let name, _) = self else { return nil }
            return name
        }

        func matches(_ handle: AgentSessionHandle?) -> Bool {
            switch self {
            case .shell: handle == nil
            case .agent(let name, let conversation): handle?.agent == name && handle?.sessionID == conversation
            }
        }
    }

    private struct LegacyTerminalLocation {
        let workspaceID: WorkspaceID
        let groupID: TabGroupID
        let tabID: TabID
        let sessionID: TerminalSessionID
    }

    func manageCurrentLocalServer(restart: Bool) {
        guard restart ? updates.canRestartLocalServer : updates.canManageLocalServer else { return }
        if let updateWindow { updateWindow.makeKeyAndOrderFront(nil) }
        else { presentUpdateDialog() }
        if restart {
            connectRestartReporting()
            // An owner that cannot restart itself is waited on with the app's own agent state.
            updates.agentBlockingCount = { [weak self] in self?.legacyRestartBlockingCount ?? 0 }
            updates.blockerChangedAt = { [weak self] in self?.legacyRestartBlockerChangedAt }
            // The dialog asks first: a restart stops every shell.
            updates.beginLocalServerRestart()
            return
        }
        Task { @MainActor in await updates.updateLocalServer() }
    }

    func cancelAutomaticLegacyMove(forTab tabID: TabID) {
        automaticLegacyMoves.removeValue(forKey: tabID)?.task.cancel()
    }

    func forgetLegacyMigrationState(forTab tabID: TabID) {
        cancelAutomaticLegacyMove(forTab: tabID)
        legacyAgentTurns.removeValue(forKey: tabID)
    }

    #if DEBUG || MYTERM_RUST_WORKSPACES
    private func observeLegacyAgentTurn(_ report: AgentActivityReport, terminal location: LegacyTerminalLocation) {
        let tabID = location.tabID
        guard let conversationID = report.sessionID,
              let process = terminalSessions[location.sessionID] as? SwiftTermTerminalSession,
              process.usesPreviousLocalServer else {
            forgetLegacyMigrationState(forTab: tabID)
            return
        }
        switch report.activity {
        case .working, .awaitingInput:
            cancelAutomaticLegacyMove(forTab: tabID)
            if let turn = legacyAgentTurns[tabID], turn.agent != report.agent || turn.conversation != conversationID {
                legacyAgentTurns.removeValue(forKey: tabID)
            }
            guard report.activity == .working, report.beginsTurn else { return }
            legacyAgentTurns[tabID] = LegacyAgentTurn(starting: report, submission: process.lastTerminalSubmission,
                                                     inputRevision: process.terminalInputRevision)
        case .finished:
            guard let turn = legacyAgentTurns[tabID], turn.matchesCompletion(report) else { return }
            legacyAgentTurns.removeValue(forKey: tabID)
            guard process.terminalInputRevision == turn.inputRevision else { return }
            scheduleAutomaticLegacyMove(.agent(name: report.agent, conversation: conversationID),
                inputRevision: turn.inputRevision, terminal: location, process: process)
        case .ready:
            // Some agents report SessionStart during compaction, while the turn is still running.
            cancelAutomaticLegacyMove(forTab: tabID)
        case .exited:
            forgetLegacyMigrationState(forTab: tabID)
        }
    }

    private func scheduleAutomaticLegacyMove(_ target: LegacyMoveTarget, inputRevision revision: UInt64,
                                             terminal location: LegacyTerminalLocation,
                                             process: SwiftTermTerminalSession) {
        guard !Self.usesStandardDevelopmentWorkspaceProfile else { return }
        cancelAutomaticLegacyMove(forTab: location.tabID)
        let token = UUID()
        let task = Task { @MainActor [weak self, weak process] in
            defer {
                if self?.automaticLegacyMoves[location.tabID]?.token == token {
                    self?.automaticLegacyMoves.removeValue(forKey: location.tabID)
                }
            }
            do {
                try await Task.sleep(for: .seconds(30))
                while let self, let process,
                      let saved = self.tab(workspaceID: location.workspaceID, tabGroupID: location.groupID,
                                           tabID: location.tabID)?.terminalSession {
                    try Task.checkCancellation()
                    guard self.terminalSessions[location.sessionID] === process,
                          process.usesPreviousLocalServer, process.terminalInputRevision == revision,
                          saved.id == location.sessionID, target.matches(saved.agentSession) else { return }
                    if self.isMovingLegacyTerminal || self.updates.isPreparingRestart || self.updates.installation == .running
                        || self.isTabInFrontOfUser(workspaceID: location.workspaceID,
                        tabGroupID: location.groupID, tabID: location.tabID)
                        || !process.canAutomaticallyMovePreviousServer(agent: target.agentName) {
                        try await Task.sleep(for: .seconds(15))
                        continue
                    }
                    if await self.moveLegacyTerminal(location, process: process, target: target, inputRevision: revision) {
                        return
                    }
                    try await Task.sleep(for: .seconds(15))
                }
            } catch is CancellationError {
                // A fresh activity report or a closing pane superseded this attempt.
            } catch {
                self?.presentTerminalNotice(error.localizedDescription, kind: .notice, sessionID: location.sessionID)
            }
        }
        automaticLegacyMoves[location.tabID] = .init(token: token, task: task)
    }

    private func moveLegacyTerminal(_ location: LegacyTerminalLocation, process: SwiftTermTerminalSession,
                                    target: LegacyMoveTarget, inputRevision: UInt64) async -> Bool {
        let (workspaceID, groupID, tabID, sessionID) = (location.workspaceID, location.groupID, location.tabID, location.sessionID)
        guard !isMovingLegacyTerminal, let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return false }
        isMovingLegacyTerminal = true
        defer { isMovingLegacyTerminal = false }
        var events: (@MainActor (TerminalSessionEvent) -> Void)?
        var bufferedEvents: [TerminalSessionEvent] = []
        var termination: TerminalSessionEvent?
        var fenced = false
        defer {
            if fenced, terminalSessions[sessionID] === process {
                process.onEvent = events
                process.setLegacyMigrationInputFenced(false)
                for event in bufferedEvents { events?(event) }
                if let termination { events?(termination) }
            }
        }
        do { try await engine.checkServerForNewSessions() }
        catch { return false }
        do {
            let beforeStopping: @MainActor () throws -> Void = {
                try Task.checkCancellation()
                guard self.terminalSessions[sessionID] === process, process.canMoveToCurrentLocalServer,
                      let saved = self.tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID)?.terminalSession,
                      saved.id == sessionID else { throw CancellationError() }
                guard process.terminalInputRevision == inputRevision,
                      !self.isSystemPoweringOff, !self.updates.isPreparingRestart, self.updates.installation != .running,
                      !self.isTabInFrontOfUser(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID),
                      self.agentAttention[tabID] != .working, self.agentAttention[tabID] != .awaitingInput,
                      target.matches(saved.agentSession),
                      let directory = saved.agentSession?.workingDirectory ?? saved.workingDirectory,
                      self.validDirectory(directory) != nil,
                      process.canAutomaticallyMovePreviousServer(agent: target.agentName) else { throw CancellationError() }
                if target.agentName != nil {
                    let settings = try self.store.resolvedSettings(for: workspaceID)
                    guard settings.restoresAgentSessions,
                          ["zsh", "bash", "fish"].contains(self.shellURL(for: settings.shell).lastPathComponent),
                          self.agentResumeCommand(for: saved, name: nil, settings: settings) != nil else { throw CancellationError() }
                }
                guard !self.store.isPersistenceSuspended else {
                    throw TerminalSessionFailure(message: "Resolve the workspace recovery error before moving this terminal.")
                }
                try self.store.updateTerminalRecentText(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
                    recentText: process.contentSnapshot(maximumCharacters: TerminalSession.maximumRecentTextBytes))
                try self.store.flush()
                process.setLegacyMigrationInputFenced(true)
                events = process.onEvent
                process.onEvent = { event in
                    if case .processTerminated = event { termination = event }
                    else {
                        if bufferedEvents.count == 64 { bufferedEvents.removeFirst() }
                        bufferedEvents.append(event)
                    }
                }
                fenced = true
            }
            guard rustTerminalsStopping.insert(sessionID).inserted else { return false }
            defer { rustTerminalsStopping.remove(sessionID) }
            if try engine.hasSavedSelection(paneID: sessionID.rawValue) {
                try await engine.stopExisting(paneID: sessionID.rawValue, beforeStopping: beforeStopping)
            } else {
                try beforeStopping()
                guard try await process.stopAttachedLegacyWorkspace() else { return true }
            }
            guard fenced, terminalSessions[sessionID] === process,
                  let saved = tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID)?.terminalSession,
                  saved.id == sessionID else { return true }
            companionHost.sessionEnded(sessionID: sessionID, workspaceID: workspaceID, groupID: groupID,
                                       tabID: tabID, message: "The terminal is restarting after a server update.")
            terminalSnapshotTasks.removeValue(forKey: sessionID)?.cancel()
            terminalSessions.removeValue(forKey: sessionID)
            process.onEvent = nil
            process.setContentChangeHandler(nil)
            process.detach()
            dismissTerminalNotice(sessionID: sessionID)
            retireAgentKeepingConversation(forTab: tabID)
            try restoreTerminalSession(saved, workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
                                       startOnCurrentLocalServer: true)
        } catch is CancellationError {
            // Input, activity or the attached session changed before the stop was sent.
            return false
        } catch {
            presentTerminalNotice("Could not update this terminal automatically. \(error.localizedDescription)",
                                  kind: .notice, sessionID: sessionID)
        }
        return true
    }
    #endif

    var needsProductionRelayBeforeStable: Bool {
        updates.installedChannel == .beta && companionHost.isLinkedToBetaRelay
    }

    static let productionRelayBeforeStableMessage = "In Companion settings, choose Production and sign in or create an account there. Pair your devices again, then switch to Stable."

    /// Select the release feed and surface any failure to retire the previously staged update.
    func changeUpdateChannel(_ channel: UpdateCheck.Channel) {
        guard !updates.isPreparingRestart else { return }
        guard channel != .stable || !needsProductionRelayBeforeStable else { return }
        cancelUpdateRestart()
        updateWindow?.close()
        updateWindow = nil
        updates.selectChannel(channel)
        guard updates.selectedChannel == channel else {
            if case .failed(let message) = updates.installation { errorDescription = message }
            return
        }
        checkForUpdates()
    }

    /// Stage the selected release after checking the requested stable-configuration recovery choice.
    func prepareUpdate(_ release: AppRelease) async {
        updateRestartError = nil
        if release.channel == .stable, needsProductionRelayBeforeStable {
            updateRestartError = Self.productionRelayBeforeStableMessage
            return
        }
        do {
            guard !store.isPersistenceSuspended else {
                throw NSError(domain: "MyTermUpdate", code: 2, userInfo: [NSLocalizedDescriptionKey: "Resolve the workspace recovery error before updating."])
            }
            persistBrowserURLs()
            persistTerminalSnapshots()
            try store.save()
            await updates.install(release: release)
        } catch { updateRestartError = error.localizedDescription }
    }

    /// The sidebar badge and the menu item land in the same place once an update is known.
    func presentAvailableUpdate() {
        guard let release = updates.status.release else { return checkForUpdates() }
        presentUpdateAvailable(release)
    }

    /// Present the available release with the appropriate native, Homebrew or manual installation action.
    private func presentUpdateAvailable(_ release: AppRelease) {
        if let updateWindow {
            updateWindow.makeKeyAndOrderFront(nil)
            return
        }
        guard updates.supportsInAppInstallation else {
            let alert = NSAlert()
            alert.messageText = "Update available — \(AppBuildDisplay.version(release.version.description, channel: release.channel))"
            alert.informativeText = "This copy was not installed with Homebrew, so the release page has the download."
            alert.addButton(withTitle: "Open the Release")
            alert.addButton(withTitle: "Later")
            alert.addButton(withTitle: "Skip This Version")
            switch alert.runModal() {
            case .alertFirstButtonReturn: _ = externalFileOpener(release.releaseURL)
            case .alertThirdButtonReturn: updates.skip(release)
            default: break
            }
            return
        }
        presentUpdateDialog(release: release)
    }

    func presentRestartResult() {
        if let updateWindow { updateWindow.makeKeyAndOrderFront(nil) }
        else { presentUpdateDialog() }
    }

    private func presentUpdateDialog(release: AppRelease? = nil) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 568, height: 420),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.title = "Update myterm"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: UpdateDialog(model: self, release: release) { [weak self] in
            self?.updateWindow?.close()
            self?.updateWindow = nil
        })
        window.contentMinSize = NSSize(width: 568, height: 300)
        updateWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func presentUpToDate(_ version: AppVersion) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "myterm is up to date"
        alert.informativeText = "You are running \(AppBuildDisplay.version(version.description, channel: updates.installedChannel)), the newest published release."
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    func beginCreatingFolder() {
        newFolderDraft = ""
        isCreatingFolder = true
    }

    func commitFolderCreation() {
        let title = newFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            isCreatingFolder = false
            return
        }
        perform { _ = try store.createFolder(title: title) }
        isCreatingFolder = false
    }

    func beginRenamingFolder(_ folderID: WorkspaceFolderID) {
        guard let folder = folders.first(where: { $0.id == folderID }) else { return }
        folderRenameDraft = folder.title
        folderBeingRenamedID = folderID
    }

    func commitFolderRename() {
        guard let folderID = folderBeingRenamedID else { return }
        let title = folderRenameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty {
            perform { try store.renameFolder(folderID, title: title) }
        }
        folderBeingRenamedID = nil
    }

    func deleteFolder(_ folderID: WorkspaceFolderID) {
        perform {
            let affectedWorkspaceIDs = workspaceIDs(in: folderID)
            try store.removeFolder(folderID)
            applyResolvedRuntimeSettings(to: affectedWorkspaceIDs)
        }
    }

    func setFolderColor(_ folderID: WorkspaceFolderID, color: WorkspaceFolderColor) {
        perform { try store.setFolderColor(folderID, color: color) }
    }

    func setFolderExpanded(_ folderID: WorkspaceFolderID, isExpanded: Bool) {
        perform { try store.setFolderExpanded(folderID, isExpanded: isExpanded) }
    }

    func setWorkspacePinned(_ workspaceID: WorkspaceID, isPinned: Bool) {
        perform { try store.setWorkspacePinned(workspaceID, isPinned: isPinned) }
    }

    func setWorkspaceColor(_ workspaceID: WorkspaceID, color: WorkspaceColor?) {
        perform { try store.setWorkspaceColor(workspaceID, color: color) }
    }

    func moveFolder(_ folderID: WorkspaceFolderID, before targetID: WorkspaceFolderID?) {
        perform { try store.moveFolder(folderID, before: targetID) }
    }

    func moveWorkspace(_ workspaceID: WorkspaceID, to folderID: WorkspaceFolderID?) {
        perform {
            try store.moveWorkspace(workspaceID, to: folderID)
            applyResolvedRuntimeSettings(to: [workspaceID])
        }
    }

    func moveWorkspace(
        _ workspaceID: WorkspaceID,
        to folderID: WorkspaceFolderID?,
        before targetID: WorkspaceID?,
        isPinned: Bool? = nil
    ) {
        perform {
            try store.moveWorkspace(workspaceID, to: folderID, before: targetID, isPinned: isPinned)
            applyResolvedRuntimeSettings(to: [workspaceID])
        }
    }

    func moveWorkspace(_ workspaceID: WorkspaceID, offset: Int) {
        perform { try store.moveWorkspace(workspaceID, offset: offset) }
    }

    func deleteWorkspace(_ workspaceID: WorkspaceID) {
        cancelPaneTabDrag()
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            errorDescription = AppModelError.workspaceUnavailable(workspaceID).localizedDescription
            return
        }
        guard confirmTerminalClose(
            tabs: workspace.allTabs,
            title: "Close \(workspace.displayTitle)?",
            confirmButtonTitle: "Close Workspace"
        ) else { return }

        performClosing(tabs: workspace.allTabs) { [self] in
            try closeWorkspace(workspace, reason: .workspaceDeleted)
        }
    }

    func selectWorkspace(_ workspaceID: WorkspaceID) {
        cancelPaneTabDrag()
        perform {
            try store.selectWorkspace(workspaceID)
            if let workspace = store.workspaces.first(where: { $0.id == workspaceID }) {
                restoreRuntimeObjects(in: workspace)
            }
            restoreFocusedPane(in: workspaceID)
            markVisibleTabsAsRead(in: workspaceID)
        }
    }

    /// The workspaces the number keys pick, in the order the sidebar shows them. A workspace in a
    /// collapsed folder has no row and no number.
    var numberedWorkspaces: [Workspace] {
        SidebarVisibleRows.workspaceOrder(folders: folders, workspaces: workspaces, includingCollapsed: false)
    }

    /// Selects the workspace the sidebar shows at `index`, counting from the top.
    func selectWorkspace(at index: Int) {
        let numbered = numberedWorkspaces
        guard numbered.indices.contains(index) else { return }
        selectWorkspace(numbered[index].id)
    }

    /// Steps through the sidebar order, wrapping at either end. Workspaces in collapsed folders
    /// stay reachable this way, and selecting one expands its folder.
    func selectAdjacentWorkspace(offset: Int) {
        let ordered = SidebarVisibleRows.workspaceOrder(folders: folders, workspaces: workspaces, includingCollapsed: true)
        guard let selectedIndex = ordered.firstIndex(where: { $0.id == store.selectedWorkspaceID }) else { return }
        let target = ordered[(selectedIndex + offset + ordered.count) % ordered.count]
        if let folderID = target.folderID,
           let folder = folders.first(where: { $0.id == folderID }), !folder.isExpanded {
            setFolderExpanded(folderID, isExpanded: true)
        }
        selectWorkspace(target.id)
    }

    func createTerminalTab() {
        perform {
            let workspaceID = store.selectedWorkspaceID
            let workingDirectory = try newSessionWorkingDirectory(for: workspaceID)
            try createTerminalTab(
                workingDirectory: workingDirectory,
                initialCommand: nil,
                workspaceID: workspaceID
            )
        }
    }

    func open(_ urls: [URL]) {
        for url in urls {
            if NewTabLinkRequest.isNewTabLink(url, schemes: newTabLinkSchemes) {
                openNewTabLink(url)
                continue
            }
            if url.scheme?.lowercased() == MyTermBrowserLauncher.workspaceRouteScheme {
                guard let destination = MyTermBrowserLauncher.browserDestination(from: url),
                      store.workspaces.contains(where: { $0.id == destination.workspaceID }) else {
                    continue
                }
                open(
                    destination.url,
                    in: destination.workspaceID,
                    besideTabID: destination.tabID,
                    paneID: destination.paneID
                )
                continue
            }
            open(url)
        }
    }

    /// The one place a clicked file or web link is routed, for terminals and conversations alike.
    func open(
        _ url: URL,
        in workspaceID: WorkspaceID? = nil,
        besideTabID: TabID? = nil,
        paneID: PaneID? = nil,
        isAgentNamed: Bool = false
    ) {
        let hasExactOrigin = workspaceID.flatMap { workspaceID in
            store.workspaces.first(where: { $0.id == workspaceID })
        }.flatMap { workspace in
            besideTabID.flatMap { tabID in workspace.tab(id: tabID) }
        }.map { tab in
            paneID == tab.paneID
        } == true

        if url.isFileURL {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                errorDescription = "The requested path does not exist: \(url.path)"
                return
            }
            if isDirectory.boolValue {
                perform {
                    try createTerminalTab(
                        workingDirectory: url,
                        initialCommand: nil,
                        workspaceID: workspaceID ?? store.selectedWorkspaceID
                    )
                }
            } else if let settings = try? store.resolvedSettings(
                for: workspaceID ?? store.selectedWorkspaceID
            ),
                      settings.matchesBrowserFile(url) {
                openFileInBrowser(
                    url,
                    in: workspaceID ?? store.selectedWorkspaceID,
                    tabID: hasExactOrigin ? besideTabID : nil,
                    paneID: hasExactOrigin ? paneID : nil
                )
            } else if workspaceID == nil,
                      Self.markdownFileExtensions.contains(url.pathExtension.lowercased()) {
                openFileInBrowser(url, in: store.selectedWorkspaceID, tabID: nil, paneID: nil)
            } else if openTextFile(
                url,
                in: workspaceID ?? store.selectedWorkspaceID,
                tabID: hasExactOrigin ? besideTabID : nil,
                paneID: hasExactOrigin ? paneID : nil,
                isAgentNamed: isAgentNamed
            ) {
                return
            } else if workspaceID != nil {
                openExternally(url, isAgentNamed: isAgentNamed)
            } else if Self.isExecutableOrScript(url) {
                createTerminalTab(
                    workingDirectory: url.deletingLastPathComponent(),
                    initialCommand: Self.shellQuote(url.path)
                )
            } else {
                openExternally(url)
            }
            return
        }

        switch url.scheme?.lowercased() {
        case "http", "https":
            if openInExternalBrowser(url, workspaceID: workspaceID ?? store.selectedWorkspaceID) {
                return
            }
            if hasExactOrigin, let workspaceID, let besideTabID, let paneID {
                createBrowserPane(url: url, in: workspaceID, tabID: besideTabID, beside: paneID)
            } else if let workspaceID {
                createBrowserTab(url: url, in: workspaceID)
            } else {
                createBrowserTab(url: url)
            }
        case "ssh":
            guard let command = Self.sshCommand(for: url) else {
                errorDescription = "The SSH URL does not include a host: \(url.absoluteString)"
                return
            }
            createTerminalTab(
                workingDirectory: FileManager.default.homeDirectoryForCurrentUser,
                initialCommand: command
            )
        default:
            errorDescription = "MyTerm cannot open \(url.absoluteString)."
        }
    }

    /// A link from a conversation pane. A page an agent asked for opens beside the conversation
    /// without taking the keyboard; a link the person clicked follows the usual rule.
    func openFromConversation(_ url: URL, fromAgent: Bool, workspaceID: WorkspaceID, tabID: TabID, paneID: PaneID) {
        let isWeb = ["http", "https"].contains(url.scheme?.lowercased())
        if fromAgent {
            guard isWeb else { return }
            if openInExternalBrowser(url, workspaceID: workspaceID, mayActivate: false) { return }
            createBrowserPane(url: url, in: workspaceID, tabID: tabID, beside: paneID, takesFocus: false)
            return
        }
        // Only the path is used below, which would open this Mac's file for another computer's name.
        if url.isFileURL, let host = url.host(), !host.isEmpty, host.lowercased() != "localhost" {
            errorDescription = "MyTerm cannot open a file on another computer: \(url.absoluteString)"
            return
        }
        // A link with no scheme is a path from the conversation's working folder.
        if url.isFileURL || (url.scheme == nil && !url.path.isEmpty) {
            openConversationFile(url.path(percentEncoded: false), paneID: paneID)
            return
        }
        // Another scheme can start any app with any instruction, so macOS is not given it.
        if url.scheme?.lowercased() == "mailto" {
            conversationFiles.composeMail(url)
            return
        }
        guard isWeb else {
            refusedConversationLink = url
            return
        }
        open(url, in: workspaceID, besideTabID: tabID, paneID: paneID)
    }

    /// The schemes a new-tab link may use: the shared workspace route, and the scheme this
    /// channel registers with macOS, which is what `open` from a script reaches.
    private var newTabLinkSchemes: Set<String> {
        [MyTermBrowserLauncher.workspaceRouteScheme, channel.authenticationCallbackScheme]
    }

    /// The file holding the secret that lets a local program skip the new-tab link prompt.
    var newTabLinkTokenURL: URL {
        terminalContinuityDirectory.appending(path: NewTabLinkToken.fileName, directoryHint: .notDirectory)
    }

    /// Makes the token file if it does not exist yet, so the user has a token to give their scripts.
    func prepareNewTabLinkToken() {
        do {
            _ = try NewTabLinkToken.loadOrCreate(at: newTabLinkTokenURL)
        } catch {
            present(error)
        }
    }

    private func openNewTabLink(_ url: URL) {
        guard store.globalSettings.acceptsNewTabLinks else {
            errorDescription = "MyTerm ignored a link that asked to open a terminal tab. To allow these links, turn on “Allow new-tab links” in Settings."
            return
        }
        let request: NewTabLinkRequest
        do {
            request = try NewTabLinkRequest.parse(url)
        } catch {
            present(error)
            return
        }

        let workspace: Workspace
        if let name = request.workspace {
            let byID = (try? WorkspaceID(uuidString: name)).flatMap { id in
                store.workspaces.first(where: { $0.id == id })
            }
            let byTitle = store.workspaces.filter {
                $0.title.compare(name, options: [.caseInsensitive]) == .orderedSame
            }
            if let byID {
                workspace = byID
            } else if byTitle.count == 1 {
                workspace = byTitle[0]
            } else if byTitle.isEmpty {
                errorDescription = "The new-tab link names a workspace that does not exist: \(name)"
                return
            } else {
                errorDescription = "The new-tab link names “\(name)”, and more than one workspace has that name. Use the workspace ID."
                return
            }
        } else {
            workspace = selectedWorkspace
        }

        let workingDirectory: URL
        if let directory = request.workingDirectory {
            guard validDirectory(directory) != nil else {
                errorDescription = "The new-tab link's folder does not exist: \(directory.path)"
                return
            }
            workingDirectory = directory
        } else {
            do {
                workingDirectory = try newSessionWorkingDirectory(for: workspace.id)
            } catch {
                present(error)
                return
            }
        }

        if !isTrustedNewTabLink(request) {
            let prompt = NewTabLinkPrompt(
                workspaceTitle: workspace.title,
                workingDirectory: workingDirectory,
                command: request.command
            )
            guard confirmNewTabLink(prompt) else { return }
        }

        selectWorkspace(workspace.id)
        perform {
            try createTerminalTab(
                workingDirectory: workingDirectory,
                initialCommand: request.command,
                workspaceID: workspace.id
            )
        }
    }

    /// A link is trusted only when it carries the token from the user's own token file. A wrong
    /// token is not an error: the link still reaches the prompt, where the user decides.
    private func isTrustedNewTabLink(_ request: NewTabLinkRequest) -> Bool {
        guard let candidate = request.token else { return false }
        do {
            guard let token = try NewTabLinkToken.load(at: newTabLinkTokenURL) else { return false }
            return NewTabLinkToken.matches(candidate, token)
        } catch {
            present(error)
            return false
        }
    }

    private static func presentNewTabLinkPrompt(_ prompt: NewTabLinkPrompt) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.command == nil
            ? "Open a terminal tab from a link?"
            : "Run a command from a link?"
        var lines = [
            "Workspace: \(prompt.workspaceTitle)",
            "Folder: \(prompt.workingDirectory.path)",
        ]
        if let command = prompt.command {
            lines.append("Command: \(command)")
        }
        lines.append("")
        lines.append("Another app or a web page opened this link. Continue only if you started it, because the command runs as you.")
        alert.informativeText = lines.joined(separator: "\n")
        let open = alert.addButton(withTitle: prompt.command == nil ? "Open Tab" : "Run Command")
        let cancel = alert.addButton(withTitle: "Cancel")
        // Return must not approve a command the user has not read, so Cancel takes the default key.
        open.keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Open a text file using the configured editor and prepared shell environment, reporting launch failures.
    private func openTextFile(
        _ url: URL,
        in workspaceID: WorkspaceID,
        tabID: TabID?,
        paneID: PaneID?,
        isAgentNamed: Bool
    ) -> Bool {
        guard let settings = try? store.resolvedSettings(for: workspaceID),
              settings.matchesNativeTextFile(url) else { return false }
        // Before the configured opener, which may itself launch what it is given.
        if isAgentNamed, Self.runsWhenOpened(url) {
            conversationFiles.reveal(url)
            return true
        }

        do {
            let template = settings.textFileOpenCommand.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !template.isEmpty else {
                openExternally(url, isAgentNamed: isAgentNamed)
                return true
            }
            if template == TerminalPreferences.defaultTextFileOpenCommand,
               !textFileOpenCommandAvailabilityChecker("ide") {
                openExternally(url, isAgentNamed: isAgentNamed)
                return true
            }

            let command = Self.textFileOpenScript(template)
            var environment = ProcessInfo.processInfo.environment
            environment.merge(
                try MyTermBrowserLauncher.preparedEnvironment(
                    executableURL: browserLauncherURL,
                    workspaceID: workspaceID,
                    tabID: tabID,
                    paneID: paneID,
                    baseEnvironment: environment,
                    runtimeDirectory: terminalContinuityDirectory.appendingPathComponent("zsh-startup", isDirectory: true)
                )
            ) { _, override in override }

            let pathPrefix: String
            if let resourceDirectory = browserLauncherURL?.deletingLastPathComponent().path {
                pathPrefix = "PATH=\(Self.shellQuote(resourceDirectory)):$PATH; "
            } else {
                pathPrefix = ""
            }

            try textFileOpenCommandRunner(
                TextFileOpenCommand(script: "\(pathPrefix)exec \(command)", path: url.path),
                environment,
                url.deletingLastPathComponent()
            ) { [weak self] terminationStatus in
                guard terminationStatus != 0 else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.openExternally(url, isAgentNamed: isAgentNamed, failureDescription: "The text-file opener exited with status \(terminationStatus).")
                }
            }
        } catch {
            openExternally(url, isAgentNamed: isAgentNamed, failureDescription: "The text-file opener could not start: \(error.localizedDescription)")
            return true
        }
        return true
    }

    private func openFileInBrowser(
        _ url: URL,
        in workspaceID: WorkspaceID,
        tabID: TabID?,
        paneID: PaneID?
    ) {
        if let tabID,
           let paneID,
           let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
           let tab = workspace.tab(id: tabID),
           tab.paneID == paneID {
            createBrowserPane(url: url, in: workspaceID, tabID: tabID, beside: paneID)
        } else if store.workspaces.contains(where: { $0.id == workspaceID }) {
            createBrowserTab(url: url, in: workspaceID)
        } else {
            createBrowserTab(url: url, in: store.selectedWorkspaceID)
        }
    }

    /// Sends a web link to the browser chosen for this workspace.
    /// Returns false when the link belongs in MyTerm's own browser, including every failure case.
    func openInExternalBrowser(_ url: URL, workspaceID: WorkspaceID, mayActivate: Bool = true) -> Bool {
        guard let settings = try? store.resolvedSettings(for: workspaceID) else { return false }
        switch ExternalBrowserCatalog.resolve(settings.webLinkDestination(for: url)) {
        case .myterm:
            return false
        case .unavailable(let description):
            errorDescription = description
            return false
        case .application(let applicationURL):
            // A link the user command-clicked in the workspace in front of them is a deliberate act,
            // so the browser should come forward. A link routed in from a workspace they are not
            // watching, or arriving while MyTerm itself is in the background, must not interrupt.
            let activate = mayActivate && workspaceID == store.selectedWorkspaceID && isApplicationActive()
            guard externalWebOpener(url, applicationURL, activate) else {
                errorDescription = "MyTerm could not open \(url.absoluteString) in \(FileManager.default.displayName(atPath: applicationURL.path))."
                return false
            }
            return true
        }
    }

    /// Where a route ends at the default application: an agent's choice of name never runs there.
    private func openExternally(_ url: URL, isAgentNamed: Bool = false, failureDescription: String? = nil) {
        if isAgentNamed, Self.runsWhenOpened(url) {
            conversationFiles.reveal(url)
            if let failureDescription { errorDescription = failureDescription }
        } else if !externalFileOpener(url) {
            errorDescription = failureDescription ?? "MyTerm could not open \(url.path) in the default macOS application."
        }
    }

    /// The template with each `{file}` replaced by `$1`, quoted for wherever it stands, or with
    /// `$1` appended when it has none. zsh never re-reads or splits what a parameter expands to.
    static func textFileOpenScript(_ template: String) -> String {
        // A command substitution is quoted on its own terms, whatever surrounds it, so the
        // contexts nest. `plain` is unquoted shell, remembering what ends it.
        enum Context { case plain(closer: Character?), single, double }
        var contexts = [Context.plain(closer: nil)]
        var script = ""
        var placed = false
        var rest = Substring(template)
        while let character = rest.first {
            let context = contexts[contexts.count - 1]
            if rest.hasPrefix("{file}") {
                rest.removeFirst("{file}".count)
                placed = true
                switch context {
                case .plain: script += "\"${1}\""
                case .single: script += "'\"${1}\"'"
                case .double: script += "${1}"
                }
                continue
            }
            rest.removeFirst()
            script.append(character)
            switch context {
            case .single:
                if character == "'" { contexts.removeLast() }
                continue
            case .plain(let closer):
                if character == closer { contexts.removeLast(); continue }
                switch character {
                case "'": contexts.append(.single)
                case "\"": contexts.append(.double)
                case "(": contexts.append(.plain(closer: ")"))
                default: break
                }
            case .double:
                if character == "\"" { contexts.removeLast(); continue }
                if character == "$", rest.first == "(" {
                    script.append(rest.removeFirst())
                    contexts.append(.plain(closer: ")"))
                }
            }
            if character == "`" {
                contexts.append(.plain(closer: "`"))
            } else if character == "\\", let escaped = rest.popFirst() {
                script.append(escaped)
            }
        }
        return placed ? script : "\(script) \"${1}\""
    }

    static func runTextFileOpenCommand(
        _ command: TextFileOpenCommand,
        environment: [String: String],
        currentDirectory: URL,
        completion: @escaping @Sendable (Int32) -> Void
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command.script, "zsh", command.path]
        process.environment = environment
        process.currentDirectoryURL = currentDirectory
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in
            completion(process.terminationStatus)
        }
        try process.run()
    }

    private static func openExternally(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    private static func openInBrowserApplication(_ url: URL, applicationURL: URL, activate: Bool) -> Bool {
        // AppKit has no synchronous "open in this application" call, so the launch is reported
        // asynchronously. Treat a started open as success and log a launch failure.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = activate
        // AppKit calls the completion handler on a LaunchServices queue, not the main thread.
        // A closure written in this main-actor method inherits main-actor isolation, and the
        // runtime traps when the handler runs off the main actor. `@Sendable` keeps it nonisolated.
        NSWorkspace.shared.open(
            [url],
            withApplicationAt: applicationURL,
            configuration: configuration
        ) { @Sendable _, error in
            guard let error else { return }
            Logger(subsystem: "com.gordonbeeming.myterm", category: "web-links").error(
                "Could not open a web link in \(applicationURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
        return true
    }

    private static func isExecutableAvailable(_ executable: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v \(shellQuote(executable)) >/dev/null 2>&1"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static let markdownFileExtensions: Set<String> = [
        "markdown", "md", "mdown", "mdx", "mkd", "mkdn",
    ]

    private static let scriptFileExtensions: Set<String> = [
        "command", "tool", "sh", "bash", "zsh", "fish", "ps1", "py", "rb", "pl", "php",
    ]

    private static func isExecutableOrScript(_ url: URL) -> Bool {
        FileManager.default.isExecutableFile(atPath: url.path)
            || scriptFileExtensions.contains(url.pathExtension.lowercased())
    }

    private func createTerminalTab(workingDirectory: URL, initialCommand: String?) {
        perform {
            try createTerminalTab(
                workingDirectory: workingDirectory,
                initialCommand: initialCommand,
                workspaceID: store.selectedWorkspaceID
            )
        }
    }

    func createTerminalTab(
        workingDirectory: URL,
        initialCommand: String?,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID? = nil
    ) throws {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            throw AppModelError.workspaceUnavailable(workspaceID)
        }
        let targetGroupID = tabGroupID ?? workspace.focusedTabGroupID
        let tabID = try store.addTerminalTab(
            to: workspaceID,
            tabGroupID: targetGroupID,
            workingDirectory: workingDirectory
        )
        restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: targetGroupID)
        guard let tab = tab(workspaceID: workspaceID, tabGroupID: targetGroupID, tabID: tabID),
              let session = tab.terminalSession else {
            throw AppModelError.tabUnavailable(tabID)
        }
        try restoreTerminalSession(
            session,
            workspaceID: workspaceID,
            tabGroupID: targetGroupID,
            tabID: tab.id,
            initialCommand: initialCommand
        )
        terminalSessions[session.id]?.focus()
    }

    func createTerminalTab(in tabGroupID: TabGroupID) {
        perform {
            let workspaceID = store.selectedWorkspaceID
            try createTerminalTab(
                workingDirectory: newSessionWorkingDirectory(for: workspaceID),
                initialCommand: nil,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID
            )
        }
    }

    /// Where a browser tab opens when nothing named a page: the local New Tab command, the group
    /// variant, and a companion asking for a browser tab without one.
    static let browserStartPage = URL(string: "https://www.google.com")

    func createBrowserTab() {
        guard let defaultURL = Self.browserStartPage else {
            errorDescription = AppModelError.defaultBrowserURLInvalid.localizedDescription
            return
        }
        createBrowserTab(url: defaultURL)
    }

    func createBrowserTab(in tabGroupID: TabGroupID) {
        guard let defaultURL = Self.browserStartPage else {
            errorDescription = AppModelError.defaultBrowserURLInvalid.localizedDescription
            return
        }
        createBrowserTab(url: defaultURL, in: store.selectedWorkspaceID, tabGroupID: tabGroupID)
    }

    private func createBrowserTab(url: URL) {
        createBrowserTab(url: url, in: store.selectedWorkspaceID)
    }

    /// Answers whether the tab is open and showing the URL, so a caller that cancelled a navigation
    /// to ask for it knows whether the navigation still has to happen.
    @discardableResult
    private func createBrowserTab(
        url: URL,
        in workspaceID: WorkspaceID,
        tabGroupID: TabGroupID? = nil,
        sourceWorkingDirectory: URL? = nil,
        profile sourceProfile: BrowserDataProfile? = nil,
        selectsNewTab: Bool = true
    ) -> Bool {
        var created = false
        perform {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            let targetGroupID = tabGroupID ?? workspace.focusedTabGroupID
            let previousTabID = workspace.group(id: targetGroupID)?.selectedTabID
            let settings = try store.resolvedSettings(for: workspaceID)
            let profile = sourceProfile ?? browserDataProfileResolver.resolve(
                scope: settings.browserDataScope,
                workspace: workspace,
                sourceWorkingDirectory: sourceWorkingDirectory
            )
            let tabID = try store.addBrowserTab(
                to: workspaceID,
                tabGroupID: targetGroupID,
                url: url,
                profile: profile
            )
            if !selectsNewTab, let previousTabID {
                try store.selectTab(
                    workspaceID: workspaceID,
                    tabGroupID: targetGroupID,
                    tabID: previousTabID
                )
            }
            guard let tab = tab(workspaceID: workspaceID, tabGroupID: targetGroupID, tabID: tabID) else {
                throw AppModelError.tabUnavailable(tabID)
            }
            if store.selectedWorkspaceID == workspaceID {
                do {
                    try restoreBrowserController(
                        for: tab,
                        tabGroupID: targetGroupID,
                        workspaceID: workspaceID
                    )
                } catch {
                    // The tab record is already in the store by now, and a controller that never
                    // loaded leaves a pane with nothing behind it. Take the tab back out so the
                    // caller can fall back to whatever it would have done without a tab.
                    let lifecycle = try? store.closeTab(
                        workspaceID: workspaceID,
                        tabGroupID: targetGroupID,
                        tabID: tabID
                    )
                    if let lifecycle {
                        handle(lifecycle)
                    }
                    throw error
                }
            }
            if selectsNewTab {
                restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: targetGroupID)
                focusContent(of: tab)
            }
            created = true
        }
        return created
    }

    func createBrowserPane(
        url: URL,
        in workspaceID: WorkspaceID,
        tabID: TabID,
        beside paneID: PaneID,
        takesFocus: Bool = true
    ) {
        perform {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            guard let sourceGroupID = workspace.groupID(containing: tabID),
                  let sourceTab = workspace.tab(groupID: sourceGroupID, tabID: tabID) else {
                throw AppModelError.tabUnavailable(tabID)
            }
            guard sourceTab.paneID == paneID else {
                throw WorkspaceStoreError.paneNotFound(paneID)
            }
            let settings = try store.resolvedSettings(for: workspaceID)
            let sourceDirectory = sourceTab.terminalSession?.workingDirectory
                ?? sourceTab.conversationSession.map { URL(fileURLWithPath: $0.folder, isDirectory: true) }
            let profile = browserDataProfileResolver.resolve(
                scope: settings.browserDataScope,
                workspace: workspace,
                sourceWorkingDirectory: sourceDirectory
            )
            let focusedGroupID = workspace.focusedTabGroupID
            defer {
                if !takesFocus, store.workspaces.first(where: { $0.id == workspaceID })?
                    .group(id: focusedGroupID) != nil {
                    perform { try store.focusTabGroup(workspaceID: workspaceID, tabGroupID: focusedGroupID) }
                }
            }
            let destinationGroupID: TabGroupID
            var placeholderTabID: TabID?
            if let adjacent = workspace.adjacentTabGroupID(to: sourceGroupID, direction: .right) {
                destinationGroupID = adjacent
            } else {
                let split = try store.splitTabGroup(
                    workspaceID: workspaceID,
                    tabGroupID: sourceGroupID,
                    edge: .right,
                    workingDirectory: sourceTab.terminalSession?.workingDirectory
                )
                destinationGroupID = split.tabGroupID
                placeholderTabID = split.tabID
            }
            if takesFocus {
                restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: destinationGroupID)
            }

            if let existingTab = store.workspaces.first(where: { $0.id == workspaceID })?
                .group(id: destinationGroupID)?
                .tabs.first(where: {
                    $0.browserSession?.url == url && $0.browserSession?.profile == profile
                }) {
                // A page that opens by itself must not take the place of what the pane is showing.
                if takesFocus {
                    try store.selectTab(
                        workspaceID: workspaceID,
                        tabGroupID: destinationGroupID,
                        tabID: existingTab.id
                    )
                    focusContent(of: existingTab)
                }
            } else {
                let browserTabID = try store.addBrowserTab(
                    to: workspaceID,
                    tabGroupID: destinationGroupID,
                    url: url,
                    profile: profile,
                    selectsCreatedTab: takesFocus || placeholderTabID != nil
                )
                guard let browserTab = tab(
                    workspaceID: workspaceID,
                    tabGroupID: destinationGroupID,
                    tabID: browserTabID
                ) else {
                    throw AppModelError.tabUnavailable(browserTabID)
                }
                if store.selectedWorkspaceID == workspaceID {
                    try restoreBrowserController(
                        for: browserTab,
                        tabGroupID: destinationGroupID,
                        workspaceID: workspaceID
                    )
                }
                if let placeholderTabID {
                    _ = try store.closeTab(
                        workspaceID: workspaceID,
                        tabGroupID: destinationGroupID,
                        tabID: placeholderTabID
                    )
                }
                if takesFocus { focusContent(of: browserTab) }
            }
        }
    }

    func selectTab(_ tabID: TabID) {
        guard let tabGroupID = selectedWorkspace.groupID(containing: tabID) else {
            errorDescription = AppModelError.tabUnavailable(tabID).localizedDescription
            return
        }
        selectTab(tabID, in: tabGroupID)
    }

    func selectTab(_ tabID: TabID, in tabGroupID: TabGroupID, focusContent: Bool = true) {
        perform {
            let workspaceID = store.selectedWorkspaceID
            try store.selectTab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
            restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: tabGroupID)
            guard let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID) else {
                throw AppModelError.tabUnavailable(tabID)
            }
            recordSessionDestination(tabID)
            if focusContent {
                self.focusContent(of: tab)
            }
            markAsRead(tabID: tabID)
        }
    }

    func selectTab(at index: Int) {
        guard let group = selectedWorkspace.focusedTabGroup,
              group.tabs.indices.contains(index) else { return }
        selectTab(group.tabs[index].id, in: group.id)
    }

    func selectAdjacentTab(offset: Int) {
        guard let group = selectedWorkspace.focusedTabGroup,
              !group.tabs.isEmpty,
              let selectedIndex = group.tabs.firstIndex(where: { $0.id == group.selectedTabID }) else { return }
        let targetIndex = (selectedIndex + offset % group.tabs.count + group.tabs.count) % group.tabs.count
        selectTab(group.tabs[targetIndex].id, in: group.id)
    }

    func closeTab(_ tabID: TabID) {
        guard let tabGroupID = selectedWorkspace.groupID(containing: tabID),
              let tab = tab(
                workspaceID: store.selectedWorkspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
              ) else {
            errorDescription = AppModelError.tabUnavailable(tabID).localizedDescription
            return
        }
        guard confirmTerminalClose(
            tabs: [tab],
            title: "Close \(tab.customTitle ?? tab.automaticDisplayTitle)?",
            confirmButtonTitle: "Close Tab"
        ) else { return }

        let workspaceID = store.selectedWorkspaceID
        performClosing(tabs: [tab]) { [self] in
            try validateTabForClose(tab, workspaceID: workspaceID, groupID: tabGroupID)
            try closeTab(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                reason: .tabClosed
            )
        }
    }

    func closeFocusedPaneOrTab() {
        guard let group = selectedWorkspace.focusedTabGroup else {
            errorDescription = AppModelError.noSelectedTab.localizedDescription
            return
        }
        let tab = group.selectedTab
        guard confirmTerminalClose(
            tabs: [tab],
            title: "Close this pane?",
            confirmButtonTitle: "Close Pane"
        ) else { return }

        let workspaceID = store.selectedWorkspaceID
        performClosing(tabs: [tab]) { [self] in
            try validateTabForClose(tab, workspaceID: workspaceID, groupID: group.id)
            let terminalSession = tab.terminalSession
            let browserSession = tab.browserSession
            if let terminalSession {
                persistTerminalSnapshot(
                    workspaceID: workspaceID,
                    tabGroupID: group.id,
                    tabID: tab.id,
                    sessionID: terminalSession.id
                )
            }
            let lifecycle = try closeTabRememberingIt(
                workspaceID: workspaceID,
                tabGroupID: group.id,
                tabID: tab.id
            )
            if let terminalSession {
                removeTerminalRuntime(terminalSession.id, reason: .paneClosed)
            } else if let browserSession {
                browserControllers.removeValue(forKey: browserSession.id)?.webView.stopLoading()
            }
            handle(lifecycle)
        }
    }

    func splitFocusedTerminal(orientation: SplitOrientation) {
        guard let group = selectedWorkspace.focusedTabGroup else {
            errorDescription = AppModelError.noFocusedTerminalTab.localizedDescription
            return
        }

        perform {
            let workspaceID = store.selectedWorkspaceID
            let source = group.selectedTab
            let workingDirectory = try (source.terminalSession?.workingDirectory
                ?? source.conversationSession.map { URL(fileURLWithPath: $0.folder, isDirectory: true) }
                ?? newSessionWorkingDirectory(for: workspaceID))
            let settings = try store.resolvedSettings(for: workspaceID)
            if let content = try newPaneTabContent(
                settings.newPaneContent, settings: settings, workspace: selectedWorkspace,
                directory: workingDirectory,
                conversationBaseFolder: { try conversationBaseFolder(from: source, in: workspaceID) }
            ) {
                let split = try store.splitTabGroup(
                    workspaceID: workspaceID,
                    tabGroupID: group.id,
                    edge: orientation == .horizontal ? .right : .bottom,
                    content: content
                )
                restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: split.tabGroupID)
                guard let tab = self.tab(
                    workspaceID: workspaceID, tabGroupID: split.tabGroupID, tabID: split.tabID
                ) else {
                    throw AppModelError.tabUnavailable(split.tabID)
                }
                if tab.browserSession != nil {
                    do {
                        try restoreBrowserController(for: tab, tabGroupID: split.tabGroupID, workspaceID: workspaceID)
                    } catch {
                        // A pane with no page behind it is worse than no pane.
                        handle(try store.closeTab(
                            workspaceID: workspaceID, tabGroupID: split.tabGroupID, tabID: split.tabID))
                        throw error
                    }
                }
                focusContent(of: tab)
                return
            }
            try splitTerminal(
                beside: group.id, in: workspaceID,
                edge: orientation == .horizontal ? .right : .bottom, workingDirectory: workingDirectory)
        }
    }

    /// Splits a pane with a new terminal and gives it the keyboard.
    func splitTerminal(
        beside tabGroupID: TabGroupID, in workspaceID: WorkspaceID, edge: PaneEdge, workingDirectory: URL
    ) throws {
        let split = try store.splitTabGroup(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            edge: edge,
            workingDirectory: workingDirectory
        )
        restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: split.tabGroupID)
        guard let tab = tab(
            workspaceID: workspaceID,
            tabGroupID: split.tabGroupID,
            tabID: split.tabID
        ), let session = tab.terminalSession else {
            throw AppModelError.tabUnavailable(split.tabID)
        }
        try restoreTerminalSession(
            session,
            workspaceID: workspaceID,
            tabGroupID: split.tabGroupID,
            tabID: split.tabID
        )
        terminalSessions[session.id]?.focus()
    }

    func focusTerminal(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        perform {
            guard let tab = tab(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            ), tab.terminalSession?.id == sessionID else {
                throw AppModelError.terminalUnavailable(sessionID)
            }
            try store.focusPane(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                paneID: tab.paneID
            )
            restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: tabGroupID)
            terminalSessions[sessionID]?.focus()
        }
    }

    func focusTabGroup(workspaceID: WorkspaceID, tabGroupID: TabGroupID, focusContent: Bool = false) {
        perform {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
                  let group = workspace.group(id: tabGroupID) else {
                throw WorkspaceStoreError.tabGroupNotFound(tabGroupID)
            }
            if workspace.focusedTabGroupID != tabGroupID {
                try store.focusTabGroup(workspaceID: workspaceID, tabGroupID: tabGroupID)
                restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: tabGroupID)
            }
            if focusContent { self.focusContent(of: group.selectedTab) }
        }
    }

    func focusPane(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        paneID: PaneID,
        focusContent: Bool = true
    ) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let locatedTab = workspace.tab(groupID: tabGroupID, tabID: tabID),
              locatedTab.paneID == paneID else { return }
        let alreadyFocused = store.selectedWorkspaceID == workspaceID
            && workspace.focusedTabGroupID == tabGroupID
            && workspace.group(id: tabGroupID)?.selectedTabID == tabID
        if alreadyFocused {
            if isApplicationActive() { markAsRead(tabID: tabID) }
            if focusContent { self.focusContent(of: locatedTab) }
            return
        }
        perform {
            let switchesWorkspace = store.selectedWorkspaceID != workspaceID
            if switchesWorkspace {
                try store.selectWorkspace(workspaceID)
            }
            try store.focusPane(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                paneID: paneID
            )
            restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: tabGroupID)
            if isApplicationActive() {
                if switchesWorkspace { markVisibleTabsAsRead(in: workspaceID) }
                markAsRead(tabID: tabID)
            }
            if focusContent,
               let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID) {
                self.focusContent(of: tab)
            }
        }
    }

    func terminalDidBecomeFirstResponder(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.tab(groupID: tabGroupID, tabID: tabID),
              tab.terminalSession?.id == sessionID else { return }
        focusPane(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            paneID: tab.paneID,
            focusContent: false
        )
    }

    func browserDidBecomeFirstResponder(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: BrowserSessionID
    ) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.tab(groupID: tabGroupID, tabID: tabID),
              tab.browserSession?.id == sessionID else { return }
        focusPane(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            paneID: tab.paneID,
            focusContent: false
        )
    }

    private func restoreFocusedPane(in workspaceID: WorkspaceID) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tab = workspace.selectedTab else {
            return
        }
        focusContent(of: tab)
    }

    func restoreSplitLayoutIfFocusing(workspaceID: WorkspaceID, tabGroupID: TabGroupID) {
        guard let maximizedGroupID = maximizedTabGroupsByWorkspace[workspaceID],
              maximizedGroupID != tabGroupID else { return }
        if store.selectedWorkspaceID == workspaceID {
            exitPaneFullScreen()
        } else {
            maximizedTabGroupsByWorkspace[workspaceID] = nil
        }
    }

    func focusTerminal(direction: PaneFocusDirection) {
        let workspace = selectedWorkspace
        guard let targetGroupID = workspace.adjacentTabGroupID(
            to: workspace.focusedTabGroupID,
            direction: direction
        ) else { return }
        focusTabGroup(
            workspaceID: store.selectedWorkspaceID,
            tabGroupID: targetGroupID,
            focusContent: true
        )
    }

    @discardableResult
    func moveTab(
        sourceTabGroupID: TabGroupID,
        tabID: TabID,
        to destinationTabGroupID: TabGroupID,
        at index: Int? = nil
    ) -> TabMovementResult {
        moveTab(
            workspaceID: store.selectedWorkspaceID,
            sourceTabGroupID: sourceTabGroupID,
            tabID: tabID,
            to: destinationTabGroupID,
            at: index
        )
    }

    @discardableResult
    func moveTab(
        workspaceID: WorkspaceID,
        sourceTabGroupID: TabGroupID,
        tabID: TabID,
        to destinationTabGroupID: TabGroupID,
        at index: Int? = nil
    ) -> TabMovementResult {
        if let failure = stoppingTerminalMovementFailure(workspaceID: workspaceID, groupID: sourceTabGroupID, tabID: tabID) {
            return .failed(message: failure.localizedDescription)
        }
        let previous = store.workspaces.first { $0.id == workspaceID }
        do {
            _ = try store.moveTab(
                workspaceID: workspaceID,
                sourceTabGroupID: sourceTabGroupID,
                tabID: tabID,
                to: destinationTabGroupID,
                at: index
            )
            rememberDepartingTerminal(in: previous)
            // A move in a workspace in the background does not change the terminal in front.
            if store.selectedWorkspaceID == workspaceID {
                recordTerminalSelection(departing: previous)
            }
            restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: destinationTabGroupID)
            if let movedTab = tab(
                workspaceID: workspaceID,
                tabGroupID: destinationTabGroupID,
                tabID: tabID
            ) {
                rebindRuntimeCallbacks(
                    for: movedTab,
                    workspaceID: workspaceID,
                    tabGroupID: destinationTabGroupID
                )
                if store.selectedWorkspaceID == workspaceID {
                    focusContent(of: movedTab)
                }
            }
            stateVersion += 1
            return .moved(destinationTabGroupID: destinationTabGroupID)
        } catch {
            present(error)
            return .failed(message: error.localizedDescription)
        }
    }

    @discardableResult
    func moveTabToNewGroup(
        sourceTabGroupID: TabGroupID,
        tabID: TabID,
        beside targetTabGroupID: TabGroupID,
        edge: PaneEdge
    ) -> TabMovementResult {
        moveTabToNewGroup(
            workspaceID: store.selectedWorkspaceID,
            sourceTabGroupID: sourceTabGroupID,
            tabID: tabID,
            beside: targetTabGroupID,
            edge: edge
        )
    }

    @discardableResult
    func moveTabToNewGroup(
        workspaceID: WorkspaceID,
        sourceTabGroupID: TabGroupID,
        tabID: TabID,
        beside targetTabGroupID: TabGroupID,
        edge: PaneEdge
    ) -> TabMovementResult {
        if let failure = stoppingTerminalMovementFailure(workspaceID: workspaceID, groupID: sourceTabGroupID, tabID: tabID) {
            return .failed(message: failure.localizedDescription)
        }
        let previous = store.workspaces.first { $0.id == workspaceID }
        do {
            guard let createdGroupID = try store.moveTabToNewGroup(
                workspaceID: workspaceID,
                sourceTabGroupID: sourceTabGroupID,
                tabID: tabID,
                beside: targetTabGroupID,
                edge: edge
            ) else {
                let message = "The tab is already the only tab in this pane."
                errorDescription = message
                return .failed(message: message)
            }
            rememberDepartingTerminal(in: previous)
            // A move in a workspace in the background does not change the terminal in front.
            if store.selectedWorkspaceID == workspaceID {
                recordTerminalSelection(departing: previous)
            }
            restoreSplitLayoutIfFocusing(workspaceID: workspaceID, tabGroupID: createdGroupID)
            if let movedTab = tab(
                workspaceID: workspaceID,
                tabGroupID: createdGroupID,
                tabID: tabID
            ) {
                rebindRuntimeCallbacks(
                    for: movedTab,
                    workspaceID: workspaceID,
                    tabGroupID: createdGroupID
                )
                if store.selectedWorkspaceID == workspaceID {
                    focusContent(of: movedTab)
                }
            }
            stateVersion += 1
            return .moved(destinationTabGroupID: createdGroupID)
        } catch {
            present(error)
            return .failed(message: error.localizedDescription)
        }
    }

    func updateSplitWeights(splitID: SplitNodeID, weights: [Double]) {
        perform {
            try store.updateSplitWeights(
                workspaceID: store.selectedWorkspaceID,
                splitID: splitID,
                weights: weights
            )
        }
    }

    func tab(workspaceID: WorkspaceID, tabGroupID: TabGroupID, tabID: TabID) -> Tab? {
        store.workspaces.first(where: { $0.id == workspaceID })?.tab(groupID: tabGroupID, tabID: tabID)
    }

    func tabTitle(workspaceID: WorkspaceID, tabGroupID: TabGroupID, tabID: TabID) -> String? {
        tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID).map {
            $0.customTitle ?? defaultTitle(for: $0)
        }
    }

    func terminalSession(for sessionID: TerminalSessionID) -> (any TerminalProcessSession)? {
        terminalSessions[sessionID]
    }

    func browserController(for sessionID: BrowserSessionID) -> BrowserSessionController? {
        browserControllers[sessionID]
    }

    func recordSessionDestination(_ tabID: TabID) {
        recentSessionTabIDs.removeAll { $0 == tabID }
        recentSessionTabIDs.insert(tabID, at: 0)
        recentSessionTabIDs = Array(recentSessionTabIDs.prefix(32))
    }

    func focusContent(of tab: Tab) {
        recordSessionDestination(tab.id)
        if let sessionID = tab.terminalSession?.id {
            terminalSessions[sessionID]?.focus()
        } else if let browserID = tab.browserSession?.id,
                  let webView = browserControllers[browserID]?.webView {
            webView.window?.makeFirstResponder(webView)
        }
    }

    func rebindRuntimeCallbacks(
        for tab: Tab,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID
    ) {
        if let session = tab.terminalSession,
           let process = terminalSessions[session.id] {
            terminalSnapshotTasks.removeValue(forKey: session.id)?.cancel()
            process.onEvent = { [weak self] event in
                self?.handle(
                    event,
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tab.id,
                    sessionID: session.id
                )
            }
            process.setContentChangeHandler { [weak self] in
                self?.scheduleTerminalSnapshot(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tab.id,
                    sessionID: session.id
                )
            }
            if let remote = process as? any TerminalRemoteSession {
                companionHost.observe(
                    session: remote,
                    workspaceID: workspaceID,
                    groupID: tabGroupID,
                    tabID: tab.id,
                    sessionID: session.id
                )
            }
        } else if let browser = tab.browserSession,
                  let controller = browserControllers[browser.id] {
            controller.onCloseRequest = { [weak self, weak controller] in
                guard let controller else { return }
                self?.requestBrowserClose(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tab.id,
                    browserID: browser.id,
                    controller: controller
                )
            }
            controller.onNewTabRequest = { [weak self, weak controller] url in
                guard let self, let controller else { return false }
                return requestBrowserNewTab(
                    url,
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tab.id,
                    browserID: browser.id,
                    controller: controller
                )
            }
            if let settings = try? store.resolvedSettings(for: workspaceID) {
                controller.allowsLocalFileJavaScript = settings.allowsLocalFileJavaScript
            }
        }
    }

    func loadBrowserAddress(_ address: String, workspaceID: WorkspaceID, tabID: TabID, browserID: BrowserSessionID) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tabGroupID = workspace.groupID(containing: tabID) else {
            errorDescription = AppModelError.tabUnavailable(tabID).localizedDescription
            return
        }
        loadBrowserAddress(
            address,
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            browserID: browserID
        )
    }

    func loadBrowserAddress(
        _ address: String,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        browserID: BrowserSessionID
    ) {
        perform {
            guard let controller = browserControllers[browserID] else {
                throw AppModelError.browserUnavailable(browserID)
            }
            let url = try BrowserURLNormalizer.normalize(address)
            try controller.load(url: url)
            guard tab(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            )?.browserSession?.id == browserID else {
                throw AppModelError.browserUnavailable(browserID)
            }
            try store.updateBrowserURL(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                url: url
            )
        }
    }

    func persistBrowserURL(
        _ url: URL,
        workspaceID: WorkspaceID,
        tabID: TabID,
        browserID: BrowserSessionID
    ) {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
              let tabGroupID = workspace.groupID(containing: tabID) else { return }
        persistBrowserURL(
            url,
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID,
            browserID: browserID
        )
    }

    func persistBrowserURL(
        _ url: URL,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        browserID: BrowserSessionID
    ) {
        perform {
            guard tab(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            )?.browserSession?.id == browserID else {
                throw AppModelError.browserUnavailable(browserID)
            }
            try store.updateBrowserURL(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                url: url
            )
        }
    }

    func toggleSidebar() {
        isSidebarVisible.toggle()
    }

    func persistTerminalSnapshots() {
        let locations = store.workspaces.flatMap { workspace in
            workspace.orderedGroups.flatMap { group in
                group.tabs.compactMap { tab -> (WorkspaceID, TabGroupID, TabID, TerminalSessionID)? in
                    guard let sessionID = tab.terminalSession?.id else { return nil }
                    return (workspace.id, group.id, tab.id, sessionID)
                }
            }
        }
        for (workspaceID, tabGroupID, tabID, sessionID) in locations {
            persistTerminalSnapshot(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
            forgetAgentSessionOfIdlePane(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
    }

    func persistBrowserURLs() {
        let updates = store.workspaces.flatMap { workspace in
            workspace.orderedGroups.flatMap { group in
                group.tabs.compactMap { tab -> (
                    workspaceID: WorkspaceID,
                    tabGroupID: TabGroupID,
                    tabID: TabID,
                    url: URL
                )? in
                    guard let browser = tab.browserSession,
                          let controller = browserControllers[browser.id],
                          let url = controller.webView.url,
                          url != browser.url else { return nil }
                    return (workspace.id, group.id, tab.id, url)
                }
            }
        }
        guard !updates.isEmpty else { return }
        perform {
            try store.updateBrowserURLs(updates)
        }
    }

    private func restoreRuntimeObjects() {
        // The local server refuses shells past its cap, so the order decides which tabs go without one.
        let entries = terminalActivity.restoreOrder(of: store.workspaces, selectedWorkspaceID: store.selectedWorkspaceID)
        for entry in entries {
            do {
                try restoreTerminalSession(
                    entry.session,
                    workspaceID: entry.workspaceID,
                    tabGroupID: entry.tabGroupID,
                    tabID: entry.tabID,
                    initialCommand: pendingStartupCommands.removeValue(forKey: entry.session.id)
                )
            } catch {
                presentTerminalNotice(error.localizedDescription, kind: .error, sessionID: entry.session.id)
            }
        }
        restoreBrowserControllers(in: store.selectedWorkspace)
    }

    private func migrateLegacySettings() throws {
        guard let legacy = browserSettings.unmigratedLegacyPreferences else { return }
        if legacy.hasValues {
            try store.updateGlobalSettings { settings in
                if let browserDataScope = legacy.browserDataScope {
                    settings.browserDataScope = browserDataScope
                }
            }
        }
        browserSettings.markTerminalPreferencesMigrationComplete()
    }

    private func migratePowerShellTextPatterns() throws {
        guard browserSettings.needsPowerShellTextPatternsMigration else { return }

        try store.updateGlobalSettings { settings in
            settings.nativeTextFilePatterns = Self.migratingPowerShellTextPatterns(
                settings.nativeTextFilePatterns
            )
        }
        for folder in store.folders where folder.settingsOverrides?.nativeTextFilePatterns != nil {
            try store.updateFolderSettings(folder.id) { overrides in
                overrides.nativeTextFilePatterns = overrides.nativeTextFilePatterns.map(
                    Self.migratingPowerShellTextPatterns
                )
            }
        }
        for workspace in store.workspaces where workspace.settingsOverrides?.nativeTextFilePatterns != nil {
            try store.updateWorkspaceSettings(workspace.id) { overrides in
                overrides.nativeTextFilePatterns = overrides.nativeTextFilePatterns.map(
                    Self.migratingPowerShellTextPatterns
                )
            }
        }
        browserSettings.markPowerShellTextPatternsMigrationComplete()
    }

    private static func migratingPowerShellTextPatterns(_ patterns: [String]) -> [String] {
        let normalized = Set(patterns.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        })
        guard normalized.contains("*.ps1") else { return patterns }

        var migrated = patterns
        for pattern in ["*.psm1", "*.psd1", "*.ps1xml", "*.cdxml"]
            where !normalized.contains(pattern) {
            migrated.append(pattern)
        }
        return migrated
    }

    private func migrateLegacyBrowserDataProfiles() throws {
        var updates = [(
            workspaceID: WorkspaceID,
            tabGroupID: TabGroupID,
            tabID: TabID,
            profile: BrowserDataProfile
        )]()
        for workspace in store.workspaces {
            let settings = try store.resolvedSettings(for: workspace.id)
            let profile = browserDataProfileResolver.resolve(
                scope: settings.browserDataScope,
                workspace: workspace
            )
            for group in workspace.orderedGroups {
                for tab in group.tabs {
                    if let browser = tab.browserSession, browser.profile == nil {
                        updates.append((workspace.id, group.id, tab.id, profile))
                    }
                }
            }
        }
        try store.updateBrowserDataProfiles(updates)
    }

    func restoreRuntimeObjects(in workspace: Workspace) {
        restoreTerminalSessions(in: workspace)
        guard workspace.id == store.selectedWorkspaceID else { return }
        restoreBrowserControllers(in: workspace)
    }

    /// Commands from an import, waiting for their terminal to start.
    ///
    /// Held in memory rather than in workspace state: a startup command is how you re-enter a piece
    /// of work once, not something that should re-run on every relaunch.
    private var pendingStartupCommands: [TerminalSessionID: String] = [:]

    private func restoreTerminalSessions(in workspace: Workspace) {
        for group in workspace.orderedGroups {
            for tab in group.tabs {
                guard let session = tab.terminalSession else { continue }
                do {
                    try restoreTerminalSession(
                        session,
                        workspaceID: workspace.id,
                        tabGroupID: group.id,
                        tabID: tab.id,
                        initialCommand: pendingStartupCommands.removeValue(forKey: session.id)
                    )
                } catch {
                    presentTerminalNotice(error.localizedDescription, kind: .error, sessionID: session.id)
                }
            }
        }
    }

    private func restoreBrowserControllers(in workspace: Workspace) {
        for group in workspace.orderedGroups {
            for tab in group.tabs {
                guard let browser = tab.browserSession else { continue }
                do {
                    try restoreBrowserController(
                        browser,
                        tabGroupID: group.id,
                        tabID: tab.id,
                        workspaceID: workspace.id
                    )
                } catch {
                    present(error)
                }
            }
        }
    }

    private func nextWorkspaceTitle() -> String {
        var number = 1
        let usedNumbers = Set(workspaces.compactMap { Self.defaultWorkspaceNumber(in: $0.title) })
        while usedNumbers.contains(number) {
            number += 1
        }
        return "Workspace \(number)"
    }

    private static func defaultWorkspaceNumber(in title: String) -> Int? {
        let prefix = "Workspace "
        guard title.hasPrefix(prefix) else { return nil }
        let suffix = title.dropFirst(prefix.count)
        guard !suffix.isEmpty,
              suffix.allSatisfy(\.isNumber),
              let number = Int(suffix),
              number > 0 else { return nil }
        return number
    }

    /// Reattach a compatible persistent terminal or restore its saved shell and agent state.
    private func restoreTerminalSession(
        _ session: TerminalSession,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        initialCommand: String? = nil,
        startOnCurrentLocalServer: Bool = false
    ) throws {
        guard terminalSessions[session.id] == nil, startsTerminalProcesses else { return }
        guard let terminalEngine else {
            throw AppModelError.terminalEngineUnavailable
        }

        let settings = try store.resolvedSettings(for: workspaceID)
        let requiresManualRecovery = session.agentSession?.requiresManualRecovery == true
        let restoresConversation = initialCommand == nil && settings.restoresAgentSessions
            && (session.agentSession.map(AgentSessionResume.canResume) == true || requiresManualRecovery)
        let agentDirectory = restoresConversation ? session.agentSession?.workingDirectory : nil
        let validAgentDirectory = agentDirectory.flatMap(validDirectory)
        let workingDirectory: URL
        if let validAgentDirectory {
            workingDirectory = validAgentDirectory
        } else if let persistedWorkingDirectory = session.workingDirectory,
           let validPersistedDirectory = validDirectory(persistedWorkingDirectory) {
            workingDirectory = validPersistedDirectory
        } else {
            workingDirectory = try newSessionWorkingDirectory(for: workspaceID)
        }
        // An agent conversation belongs to the directory it ran in, so a pane that had to fall back
        // to another directory has nothing there to rejoin.
        let keepsSavedDirectory = agentDirectory.map { $0.standardizedFileURL == workingDirectory }
            ?? (session.workingDirectory?.standardizedFileURL == workingDirectory)
        if session.workingDirectory?.standardizedFileURL != workingDirectory {
            try store.updateTerminalWorkingDirectory(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                workingDirectory: workingDirectory
            )
        }
        if !keepsSavedDirectory, !requiresManualRecovery {
            // The conversation and its name go with the directory, whether or not the pane then
            // starts. Left beside the fallback path, a later attempt would see a directory that
            // exists and rejoin a conversation from one that does not.
            if session.agentSession != nil || session.agentTitle != nil {
                try store.updateTerminalAgentSession(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    agentSession: nil
                )
                try store.updateTerminalAgentTitle(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    agentTitle: nil
                )
            }
        }
        let resumeCommand = keepsSavedDirectory ? agentResumeCommand(
            for: session,
            name: tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.customTitle,
            settings: settings
        ) : nil
        let process = try terminalEngine.makeSession(
            configuration: TerminalSessionConfiguration(
                shell: shellURL(for: settings.shell),
                workingDirectory: workingDirectory,
                initialCommand: initialCommand ?? resumeCommand,
                environment: MyTermBrowserLauncher.preparedEnvironment(
                    executableURL: browserLauncherURL,
                    workspaceID: workspaceID,
                    tabID: tabID,
                    paneID: session.paneID,
                    runtimeDirectory: terminalContinuityDirectory.appendingPathComponent("zsh-startup", isDirectory: true)
                ),
                runtimeConfiguration: runtimeConfiguration(for: settings),
                restoredOutput: session.recentText,
                continuityIdentifier: session.id.rawValue,
                continuityDirectory: terminalContinuityDirectory
            )
        )
        if initialCommand == nil, resumeCommand != nil {
            pendingInitialAgentResumes[session.id] = session.agentSession
        }
        process.onEvent = { [weak self] event in
            self?.handle(
                event,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: session.id
            )
        }
        process.setContentChangeHandler { [weak self] in
            self?.scheduleTerminalSnapshot(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: session.id
            )
        }
        if let remote = process as? any TerminalRemoteSession {
            companionHost.observe(
                session: remote,
                workspaceID: workspaceID,
                groupID: tabGroupID,
                tabID: tabID,
                sessionID: session.id
            )
        }
        terminalSessions[session.id] = process
        do {
            // A helper must never outlive an app crash before its pane identity reaches disk.
            try store.flush()
            noteLegacyRestartBlocker()
            #if DEBUG || MYTERM_RUST_WORKSPACES
            if startOnCurrentLocalServer {
                guard let localProcess = process as? SwiftTermTerminalSession else {
                    throw AppModelError.terminalEngineUnavailable
                }
                try localProcess.startOnCurrentLocalServer()
            } else {
                try process.start()
            }
            #else
            try process.start()
            #endif
        } catch {
            terminalSessions.removeValue(forKey: session.id)
            pendingInitialAgentResumes.removeValue(forKey: session.id)
            throw error
        }
        syncServerRestoreCommand(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
        if settings.restoresAgentSessions, terminalNotices[session.id] == nil,
           let notice = manualAgentRecoveryNotice(for: session.agentSession) {
            presentTerminalNotice(notice, kind: .error, sessionID: session.id)
        }
        // A pane that comes back without its resume command comes back to a prompt, and a pane at
        // its prompt has left its conversation. The name goes with it, whether or not there was a
        // handle to resume. Cleared only once the pane is running: a pane that failed to start has
        // no prompt either, and keeps its conversation for the next attempt.
        if process.isRunning, keepsSavedDirectory, !requiresManualRecovery,
           initialCommand == nil, resumeCommand == nil,
           session.agentSession != nil || session.agentTitle != nil {
            do {
                try store.updateTerminalAgentSession(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    agentSession: nil
                )
                try store.updateTerminalAgentTitle(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    agentTitle: nil
                )
            } catch {
                removeTerminalRuntime(session.id, reason: .restoreFailed)
                throw error
            }
        }
    }

    private func restoreBrowserController(
        for tab: Tab,
        tabGroupID: TabGroupID,
        workspaceID: WorkspaceID
    ) throws {
        guard let browser = tab.browserSession else { throw AppModelError.browserTabRequired(tab.id) }
        try restoreBrowserController(
            browser,
            tabGroupID: tabGroupID,
            tabID: tab.id,
            workspaceID: workspaceID
        )
    }

    private func restoreBrowserController(
        _ browser: BrowserSession,
        tabGroupID: TabGroupID,
        tabID: TabID,
        workspaceID: WorkspaceID
    ) throws {
        guard browserControllers[browser.id] == nil else { return }
        let settings = try store.resolvedSettings(for: workspaceID)
        let profile: BrowserDataProfile
        if let existingProfile = browser.profile {
            profile = existingProfile
        } else {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            profile = browserDataProfileResolver.resolve(
                scope: settings.browserDataScope,
                workspace: workspace
            )
            try store.updateBrowserDataProfile(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                profile: profile
            )
        }

        let controller = browserSessionFactory.makeSession(profile: profile)
        controller.allowsLocalFileJavaScript = settings.allowsLocalFileJavaScript
        controller.onCloseRequest = { [weak self, weak controller] in
            guard let controller else { return }
            self?.requestBrowserClose(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                browserID: browser.id,
                controller: controller
            )
        }
        controller.onNewTabRequest = { [weak self, weak controller] url in
            guard let self, let controller else { return false }
            return requestBrowserNewTab(
                url,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                browserID: browser.id,
                controller: controller
            )
        }
        try controller.load(url: browser.url)
        browserControllers[browser.id] = controller
    }

    /// Answers whether a tab was opened, so a caller that cancelled a navigation to ask knows to let
    /// the original one through instead.
    private func requestBrowserNewTab(
        _ url: URL,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        browserID: BrowserSessionID,
        controller: BrowserSessionController
    ) -> Bool {
        guard browserControllers[browserID] === controller,
              let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID),
              let browser = tab.browserSession,
              browser.id == browserID,
              Self.canOpenNewBrowserTab(url, from: controller.webView.url) else {
            return false
        }
        return createBrowserTab(
            url: url,
            in: workspaceID,
            tabGroupID: tabGroupID,
            profile: browser.profile,
            selectsNewTab: false
        )
    }

    private static func canOpenNewBrowserTab(_ url: URL, from sourceURL: URL?) -> Bool {
        switch url.scheme?.lowercased() {
        case "http", "https":
            true
        case "file":
            sourceURL?.isFileURL == true
        default:
            false
        }
    }

    private func requestBrowserClose(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        browserID: BrowserSessionID,
        controller: BrowserSessionController
    ) {
        guard browserControllers[browserID] === controller,
              let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID),
              let browser = tab.browserSession,
              browser.id == browserID else {
            return
        }
        perform {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            if workspace.allTabs.count == 1 {
                try createTerminalTab(
                    workingDirectory: newSessionWorkingDirectory(for: workspaceID),
                    initialCommand: nil,
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID
                )
            }
            let lifecycle = try closeTabRememberingIt(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            )
            browserControllers.removeValue(forKey: browser.id)?.webView.stopLoading()
            handle(lifecycle)
        }
    }

    private func handle(
        _ event: TerminalSessionEvent,
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        switch event {
        case .workingDirectoryChanged(let directory):
            perform {
                try store.updateTerminalWorkingDirectory(
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    workingDirectory: directory
                )
            }
            syncServerRestoreCommand(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
            companionHost.workspaceDidChange()
        case .openURL(let url):
            guard let tab = tab(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            ), tab.terminalSession?.id == sessionID else {
                open(url, in: workspaceID)
                return
            }
            open(url, in: workspaceID, besideTabID: tabID, paneID: tab.paneID)
        case .failed(let error):
            cancelReconnectNotice(sessionID: sessionID)
            presentTerminalNotice(error.localizedDescription, kind: .error, sessionID: sessionID)
            companionHost.sessionEnded(
                sessionID: sessionID,
                workspaceID: workspaceID,
                groupID: tabGroupID,
                tabID: tabID,
                message: error.localizedDescription
            )
        case .transportAttached:
            cancelReconnectNotice(sessionID: sessionID)
            if terminalNotices[sessionID]?.kind == .reconnecting {
                dismissTerminalNotice(sessionID: sessionID)
                if let notice = enabledManualAgentRecoveryNotice(for: sessionID) {
                    presentTerminalNotice(notice, kind: .error, sessionID: sessionID)
                }
            }
            guard let remote = terminalSessions[sessionID] as? any TerminalRemoteSession else { return }
            companionHost.observe(session: remote, workspaceID: workspaceID, groupID: tabGroupID,
                                  tabID: tabID, sessionID: sessionID)
            companionHost.workspaceDidChange()
        case .transportInterrupted(let message):
            noteLegacyRestartBlocker()
            scheduleReconnectNotice(message, sessionID: sessionID)
        case .idleShellStarted:
            guard liveAgentTabs[tabID] == nil,
                  tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
                    .terminalSession?.agentSession?.requiresManualRecovery != true else { return }
            forgetAgent(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID)
        case .shellPromptReady(let inputRevision):
            #if DEBUG || MYTERM_RUST_WORKSPACES
            guard liveAgentTabs[tabID] == nil,
                  let process = terminalSessions[sessionID] as? SwiftTermTerminalSession,
                  tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession?.agentSession == nil else { return }
            scheduleAutomaticLegacyMove(.shell, inputRevision: inputRevision,
                terminal: .init(workspaceID: workspaceID, groupID: tabGroupID, tabID: tabID, sessionID: sessionID),
                process: process)
            #endif
        case .shellCommandStarted:
            cancelAutomaticLegacyMove(forTab: tabID)
        case .runtimeNotice(let message):
            presentTerminalNotice(message, kind: .notice, sessionID: sessionID)
        case .fallbackResumeDispatchFailed(let command, let rearmID, let failure):
            guard let tab = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID),
                  let session = tab.terminalSession, session.id == sessionID, let recovery = session.agentSession,
                  agentRunIDs[tabID] == rearmID,
                  let settings = try? store.resolvedSettings(for: workspaceID),
                  agentResumeCommand(for: session, name: tab.customTitle, settings: settings) == command else { return }
            recordAgentResumeDispatchFailure(
                recovery, workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID
            )
            presentTerminalNotice(failure.localizedDescription, kind: .error, sessionID: sessionID)
        case .initialCommandFailed(let error):
            if let recovery = pendingInitialAgentResumes.removeValue(forKey: sessionID) {
                recordAgentResumeDispatchFailure(
                    recovery, workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID
                )
            }
            presentTerminalNotice(error.localizedDescription, kind: .error, sessionID: sessionID)
        case .runtimeOperationFailed(let error):
            presentTerminalNotice(error.localizedDescription, kind: .error, sessionID: sessionID)
        case .initialCommandSentAfterDelay:
            pendingInitialAgentResumes.removeValue(forKey: sessionID)
            dismissTerminalNotice(sessionID: sessionID)
        case .processTerminated(let exitCode):
            pendingInitialAgentResumes.removeValue(forKey: sessionID)
            cancelReconnectNotice(sessionID: sessionID)
            if let exitCode, exitCode != 0 {
                presentTerminalNotice("Terminal exited with status \(exitCode).", kind: .error, sessionID: sessionID)
            }
            companionHost.sessionEnded(
                sessionID: sessionID,
                workspaceID: workspaceID,
                groupID: tabGroupID,
                tabID: tabID,
                message: exitCode.map { "Terminal exited with status \($0)." } ?? "Terminal closed."
            )
            // Nothing is running in a pane whose shell has gone, whatever the last hook said, and
            // the foreground poll that would have noticed an agent killed before it has stopped.
            // Markers are forwarded asynchronously, so one can still be queued behind this event;
            // dropping the callback keeps it from putting an agent back into a dead pane.
            #if DEBUG || MYTERM_RUST_WORKSPACES
            if (terminalSessions[sessionID] as? SwiftTermTerminalSession)?.rustRecovery == nil {
                terminalSessions[sessionID]?.onEvent = nil
            }
            #else
            terminalSessions[sessionID]?.onEvent = nil
            #endif
            // A shell that was hung up or killed took its agent with it, but the agent never left
            // its conversation; only a shell that exited by itself has nothing to resume.
            if Self.shellWasStopped(exitCode: exitCode) || isSystemPoweringOff {
                stoppedShellSessions.insert(sessionID)
                retireAgentKeepingConversation(forTab: tabID)
            } else {
                forgetAgent(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID)
            }
        case .foregroundProcessChanged(let name):
            let identity = name.flatMap {
                AgentIdentity(agentName: $0 == CodexLauncher.statusline.rawValue ? "codex" : $0)
            }
            setIfChanged(\.foregroundAgentTabs, forTab: tabID, to: identity)
            updateForegroundClaudeAccount(
                identity == .claude ? terminalSessions[sessionID]?.foregroundClaudeConfiguration : nil,
                forTab: tabID
            )
            // The shell back in front of a pane that held an agent means the agent left without
            // its own hook saying so. Everything that hook would have retired is retired here.
            guard name == nil, liveAgentTabs[tabID] != nil else { return }
            // An agent whose shell was replaced, as in a server restart, never left its
            // conversation. Forgetting it would also withdraw the resume the server may be retrying.
            let shell = terminalSessions[sessionID]?.shellProcessID
            let lostItsShell = shell != nil && agentShells[tabID] != nil && agentShells[tabID] != shell
            if isSystemPoweringOff || lostItsShell {
                retireAgentKeepingConversation(forTab: tabID)
            } else {
                forgetAgent(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID, sessionID: sessionID)
            }
        case .agentActivity(let incomingReport), .restoredAgentActivity(let incomingReport):
            var report = incomingReport
            // A session host older than the account marker replays reports without it after a
            // relaunch, and the account would be forgotten until Claude's next hook. What a hook
            // reported earlier for this same conversation is the best answer; the running process
            // is only a guess, since another Claude can run below the same shell under another
            // sign-in, so it is asked only when nothing was saved.
            if report.agent == AgentIdentity.claude.rawValue, report.claudeConfiguration == nil,
               let configuration = savedClaudeConfiguration(for: report, workspaceID: workspaceID,
                                                            tabGroupID: tabGroupID, tabID: tabID)
                   ?? terminalSessions[sessionID]?.foregroundClaudeConfiguration {
                report = report.replacingClaudeConfiguration(configuration)
            }
            let isRestoration: Bool
            if case .restoredAgentActivity = event { isRestoration = true }
            else { isRestoration = false }
            // A report about a conversation the pane has already left says nothing about the one
            // it is in now, so neither the cook nor the session hears it.
            let terminal = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession
            if let terminal, isReportOfALeftConversation(report, tabID: tabID, in: terminal) {
                return
            }
            if !isRestoration, report.activity != .exited {
                agentHookReportDates[tabID] = Date()
                agentShells[tabID] = terminalSessions[sessionID]?.shellProcessID
            }
            if !isRestoration, report.activity == .ready, let saved = terminal?.agentSession,
               terminal?.id == sessionID, saved.resumeDispatchFailed == true,
               saved.agent == report.agent, saved.sessionID == report.sessionID {
                // A live startup can repeat the saved screen's report exactly after a manual retry.
                nativeAgentReportFilters.removeValue(forKey: tabID)
            }
            guard let accepted = nativeAgentReportFilters[tabID, default: AgentReportFilter()].process(report) else {
                // A dropped report is a repeat or a straggler, so it never changes which conversation
                // the pane holds. A repeat from the conversation it does hold still says which
                // account that Claude signed in with.
                if report.agent == AgentIdentity.claude.rawValue, report.activity != .exited,
                   report.claudeConfiguration != nil, let reportedSession = report.sessionID,
                   let saved = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?
                       .terminalSession?.agentSession,
                   saved.agent == report.agent, saved.sessionID == reportedSession {
                    recordClaudeAccount(report, tabID: tabID)
                    // An account the hook itself named, not one looked up from the process, is
                    // what recovery should resume under.
                    if let confirmed = incomingReport.claudeConfiguration, saved.claudeConfiguration != confirmed,
                       let updated = AgentSessionHandle(agent: saved.agent, sessionID: saved.sessionID,
                                                        workingDirectory: saved.workingDirectory,
                                                        codexLauncher: saved.codexLauncher,
                                                        claudeConfiguration: confirmed) {
                        updateAgentSession(updated, workspaceID: workspaceID, tabGroupID: tabGroupID,
                                           tabID: tabID, current: saved)
                    }
                }
                return
            }
            report = accepted
            // Read before the report is recorded, which would show it.
            let turnMayBeActive = agentAttention[tabID] == .working || agentAttention[tabID] == .awaitingInput
            let filedByStatus = agentActivityFiledByStatus.remove(tabID) != nil
                && agentLastReportedActivity[tabID] == report.activity
            agentLastReportedActivity[tabID] = report.activity
            if !filedByStatus {
                recordAgentActivity(
                    report,
                    workspaceID: workspaceID,
                    tabGroupID: tabGroupID,
                    tabID: tabID,
                    isRestoration: isRestoration
                )
            }
            recordAgentSession(
                report,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID,
                isRestoration: isRestoration,
                turnMayBeActive: turnMayBeActive
            )
            recordAgentPresence(
                report,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID
            )
            #if DEBUG || MYTERM_RUST_WORKSPACES
            if !isRestoration && !report.isStatusSnapshot {
                observeLegacyAgentTurn(report, terminal: .init(workspaceID: workspaceID, groupID: tabGroupID,
                                                                     tabID: tabID, sessionID: sessionID))
            } else if report.activity != .ready && report.activity != .finished {
                cancelAutomaticLegacyMove(forTab: tabID)
            }
            #endif
            if let title = report.sessionTitle {
                recordAgentTitle(title, workspaceID: workspaceID, tabGroupID: tabGroupID,
                                 tabID: tabID, sessionID: sessionID)
            }
        case .programStatus(let report):
            if let agent = report.agentName,
               let activity = report.correctedActivity(after: agentLastReportedActivity[tabID]) {
                agentLastReportedActivity[tabID] = activity
                agentActivityFiledByStatus.insert(tabID)
                // Attention only: the report has no conversation ID, so session recovery stays with the hooks.
                recordAgentActivity(AgentActivityReport(agent: agent, activity: activity),
                                    workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)
            }
            let line = report.statusLine(replacing: agentStatusLines[tabID])
            guard line != agentStatusLines[tabID] else { return }
            agentStatusLines[tabID] = line
            companionHost.workspaceDidChange()
        case .titleChanged(let title):
            recordAgentTitle(
                title,
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
    }

    private func cleanUpRuntimeObjects(in workspace: Workspace, reason: TerminalStopReason) {
        for tab in workspace.allTabs {
            cleanUpRuntimeObjects(in: tab, reason: reason)
        }
    }

    private func performClosing(tabs: [Tab], mutation: @escaping @MainActor () throws -> Void) {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        if terminalEngine is LocalRustWorkspaceTerminalEngine && tabs.contains(where: { $0.terminalSession != nil }) {
            Task { @MainActor [self] in
                do {
                    try await stopRustTerminalsBeforeClosing(tabs)
                    perform { try mutation() }
                } catch {
                    present(error)
                }
            }
            return
        }
        #endif
        perform { try mutation() }
    }

    private func stopRustTerminalsBeforeClosing(_ tabs: [Tab]) async throws {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let engine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return }
        let ids = tabs.compactMap { $0.terminalSession?.id }
        guard rustTerminalsStopping.isDisjoint(with: ids) else {
            throw TerminalSessionFailure(message: "A terminal in this selection is already closing.")
        }
        rustTerminalsStopping.formUnion(ids)
        defer { rustTerminalsStopping.subtract(ids) }
        // Preserve the pane and its saved selection if the server cannot stop its shell.
        do {
            for id in ids {
                let session = terminalSessions[id] as? SwiftTermTerminalSession
                await session?.waitForPendingRustWorkspaceStart()
                if try engine.hasSavedSelection(paneID: id.rawValue) {
                    try await engine.stopExisting(paneID: id.rawValue)
                } else if try await session?.stopAttachedLegacyWorkspace() != true {
                    try await PersistentTerminalRuntime.stopExistingAsync(identifier: id.rawValue,
                        directory: terminalContinuityDirectory, waitsForExit: true)
                }
            }
        } catch {
            // The panes stay open, so any that were waiting for their server go back to waiting.
            for id in ids { (terminalSessions[id] as? SwiftTermTerminalSession)?.resumeAutomaticRecoveryAfterFailedStop() }
            throw error
        }
        #endif
    }

    private func closeWorkspace(_ workspace: Workspace, reason: TerminalStopReason) throws {
        guard let current = store.workspaces.first(where: { $0.id == workspace.id }),
              Set(current.allTabs.map(\.id)) == Set(workspace.allTabs.map(\.id)),
              Set(current.allTabs.compactMap { $0.terminalSession?.id })
                == Set(workspace.allTabs.compactMap { $0.terminalSession?.id }) else {
            throw TerminalSessionFailure(message: "The workspace changed while closing. Try again.")
        }
        if reopensClosedItems {
            // The remembered workspace must carry each terminal's latest output, not the last
            // scheduled snapshot, because cleanup cancels any snapshot still pending.
            for group in current.orderedGroups {
                for tab in group.tabs {
                    guard let sessionID = tab.terminalSession?.id else { continue }
                    persistTerminalSnapshot(
                        workspaceID: current.id,
                        tabGroupID: group.id,
                        tabID: tab.id,
                        sessionID: sessionID
                    )
                }
            }
        }
        try removeWorkspaceRememberingIt(workspace.id)
        terminalSnippetStore.removeWorkspace(workspace.id.rawValue)
        maximizedTabGroupsByWorkspace[workspace.id] = nil
        cleanUpRuntimeObjects(in: current, reason: reason)
        restoreRuntimeObjects(in: store.selectedWorkspace)
    }

    private func validateTabForClose(_ original: Tab, workspaceID: WorkspaceID, groupID: TabGroupID) throws {
        guard let current = tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: original.id),
              current.terminalSession?.id == original.terminalSession?.id else {
            throw TerminalSessionFailure(message: "The pane changed while closing. Try again.")
        }
    }

    private func cleanUpRuntimeObjects(in tab: Tab, reason: TerminalStopReason) {
        if let conversation = tab.conversationSession {
            conversations.release(conversation.paneID)
        }
        if let browser = tab.browserSession {
            browserControllers.removeValue(forKey: browser.id)?.webView.stopLoading()
        }
        if let sessionID = tab.terminalSession?.id {
            removeTerminalRuntime(sessionID, reason: reason)
        }
        forgetAgentAttention(forTab: tab.id)
        forgetAgentPresence(forTab: tab.id)
        if retiredAgentSessions[tab.id] != nil { retiredAgentSessions.removeValue(forKey: tab.id) }
    }

    private func closeTab(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        reason: TerminalStopReason
    ) throws {
        guard let closingTab = tab(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        ) else {
            throw AppModelError.tabUnavailable(tabID)
        }
        if let sessionID = closingTab.terminalSession?.id {
            persistTerminalSnapshot(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
        let lifecycle = try closeTabRememberingIt(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        )
        cleanUpRuntimeObjects(in: closingTab, reason: reason)
        handle(lifecycle)
    }

    /// Removes a tab from the store and remembers what went, so Undo can bring it back. The tab is
    /// read again here, after the callers' snapshot writes, so the remembered copy carries the
    /// terminal text that was persisted on the way out.
    private func closeTabRememberingIt(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID
    ) throws -> WorkspaceLifecycleChange {
        let workspaceIndex = store.workspaces.firstIndex(where: { $0.id == workspaceID })
        let group = store.workspaces.first(where: { $0.id == workspaceID })?.group(id: tabGroupID)
        let tabIndex = group?.tabs.firstIndex(where: { $0.id == tabID })
        let closingTab = tabIndex.flatMap { group?.tabs[$0] }
        let lifecycle = try store.closeTab(
            workspaceID: workspaceID,
            tabGroupID: tabGroupID,
            tabID: tabID
        )
        if let removedWorkspace = lifecycle.removedWorkspace, let workspaceIndex {
            rememberClosed(.workspace(removedWorkspace, index: workspaceIndex))
        } else if let closingTab, let tabIndex {
            rememberClosed(.tab(workspaceID: workspaceID, tabGroupID: tabGroupID, index: tabIndex, tab: closingTab))
        }
        return lifecycle
    }

    private func removeWorkspaceRememberingIt(_ workspaceID: WorkspaceID) throws {
        guard let index = store.workspaces.firstIndex(where: { $0.id == workspaceID }) else {
            throw AppModelError.workspaceUnavailable(workspaceID)
        }
        let workspace = store.workspaces[index]
        try store.removeWorkspace(workspaceID)
        rememberClosed(.workspace(workspace, index: index))
    }

    private func tab(workspaceID: WorkspaceID, tabID: TabID) -> Tab? {
        store.workspaces.first(where: { $0.id == workspaceID })?.tab(id: tabID)
    }

    private func handle(_ lifecycle: WorkspaceLifecycleChange) {
        if let removedWorkspace = lifecycle.removedWorkspace {
            // Closing a final tab can remove its workspace too. Preserve scoped entries only if
            // the store retained that identity, rather than treating every tab close as deletion.
            if !store.workspaces.contains(where: { $0.id == removedWorkspace.id }) {
                terminalSnippetStore.removeWorkspace(removedWorkspace.id.rawValue)
            }
            maximizedTabGroupsByWorkspace[removedWorkspace.id] = nil
            cleanUpRuntimeObjects(in: removedWorkspace, reason: .workspaceRemovedWithLastTab)
        }
        if let replacementWorkspace = lifecycle.replacementWorkspace {
            restoreRuntimeObjects(in: replacementWorkspace)
        } else if let selectedWorkspace = store.workspaces.first(where: {
            $0.id == lifecycle.selectedWorkspaceID
        }) {
            restoreRuntimeObjects(in: selectedWorkspace)
        }
        // Closing moves the selection to a neighbour, which is as much reaching a tab as clicking
        // it. Only while MyTerm is in front, though: a page can close its own tab with nobody at
        // the Mac.
        if isApplicationActive() {
            markVisibleTabsAsRead()
        }
    }

    private func removeTerminalRuntime(_ sessionID: TerminalSessionID, reason: TerminalStopReason) {
        // A stopped host hangs up its shell and every job in it. Recording the cause here is the
        // only way to tell a deliberate close apart from an unexplained exit after the fact.
        Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
            .notice("Stopping terminal \(sessionID.rawValue.uuidString.lowercased(), privacy: .public): \(reason.rawValue, privacy: .public)")
        terminalSnapshotTasks.removeValue(forKey: sessionID)?.cancel()
        terminalNotices.removeValue(forKey: sessionID)
        cancelReconnectNotice(sessionID: sessionID)
        stoppedShellSessions.remove(sessionID)
        pendingInitialAgentResumes.removeValue(forKey: sessionID)
        guard let process = terminalSessions.removeValue(forKey: sessionID) else {
            let directory = terminalContinuityDirectory
            Task { @MainActor [weak self] in
                do {
                    #if DEBUG || MYTERM_RUST_WORKSPACES
                    if let engine = self?.terminalEngine as? LocalRustWorkspaceTerminalEngine,
                       try engine.hasSavedSelection(paneID: sessionID.rawValue) {
                        try await engine.stopExisting(paneID: sessionID.rawValue)
                        return
                    }
                    #endif
                    try await PersistentTerminalRuntime.stopExistingAsync(identifier: sessionID.rawValue, directory: directory)
                } catch {
                    Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-continuity")
                        .error("Could not close terminal host: \(error.localizedDescription, privacy: .public)")
                    self?.present(error)
                }
            }
            return
        }
        // Bytes the process already wrote can still be parsed after this, and a hook that fires
        // as the agent is hung up can still reach the PTY. Neither may touch a tab that is gone,
        // or undo the snapshot a quit has just written.
        process.onEvent = nil
        process.setContentChangeHandler(nil)
        process.terminate()
    }

    /// Writes whatever the coalesced store has not written yet. Quitting is the one moment the
    /// next run loop turn never comes.
    func persistWorkspaceStore() {
        perform { try store.flush() }
    }

    /// Stops all sessions deliberately, including PTYs owned by persistent helpers.
    func terminateTerminalSessions() {
        // removeTerminalRuntime mutates terminalSessions, so iterate a snapshot of the keys.
        for sessionID in Array(terminalSessions.keys) {
            removeTerminalRuntime(sessionID, reason: .allSessionsTerminated)
        }
    }

    /// The helper owns the PTY across app lifetimes. Closing an individual pane still calls
    /// terminate(), while quitting only releases attachments after the workspace has been saved.
    func detachTerminalSessions() {
        for task in terminalSnapshotTasks.values { task.cancel() }
        terminalSnapshotTasks.removeAll()
        for process in terminalSessions.values {
            process.onEvent = nil
            process.setContentChangeHandler(nil)
            process.detach()
        }
        terminalSessions.removeAll()
    }

    private func scheduleTerminalSnapshot(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        // A throttle, not a debounce. Restarting the timer on every content change starves a
        // session that never goes quiet: an agent streaming output would reset the window forever
        // and never record anything. Leaving a pending capture alone bounds the work at one
        // snapshot per window per session, measured from the first change of a burst.
        //
        // This window runs before the store's own deferred write, so the two add up: output
        // produced just after a capture is at risk for this delay plus the store's interval, and
        // it is the pair that sets how much a crash can cost. Quit captures and flushes both.
        guard terminalSnapshotTasks[sessionID] == nil else { return }
        let delay = terminalSnapshotDelayNanoseconds
        terminalSnapshotTasks[sessionID] = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled else { return }
            self?.persistTerminalSnapshot(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                sessionID: sessionID
            )
        }
    }

    private func persistTerminalSnapshot(
        workspaceID: WorkspaceID,
        tabGroupID: TabGroupID,
        tabID: TabID,
        sessionID: TerminalSessionID
    ) {
        terminalSnapshotTasks.removeValue(forKey: sessionID)?.cancel()
        guard let process = terminalSessions[sessionID] else { return }
        let output = process.contentSnapshot(maximumCharacters: TerminalSession.maximumRecentTextBytes)
        if let terminal = tab(workspaceID: workspaceID, tabGroupID: tabGroupID, tabID: tabID)?.terminalSession,
           terminal.agentSession == nil,
           let recovered = (process as? SwiftTermTerminalSession)?.foregroundClaudeConversation {
            updateAgentSession(recovered, workspaceID: workspaceID, tabGroupID: tabGroupID,
                               tabID: tabID, current: terminal.agentSession)
        }
        perform {
            try store.updateTerminalRecentText(
                workspaceID: workspaceID,
                tabGroupID: tabGroupID,
                tabID: tabID,
                recentText: output
            )
        }
    }

    private func workspaceIDs(in folderID: WorkspaceFolderID) -> Set<WorkspaceID> {
        Set(store.workspaces.lazy.filter { $0.folderID == folderID }.map(\.id))
    }

    func applyResolvedRuntimeSettings(to workspaceIDs: Set<WorkspaceID>) {
        for workspaceID in workspaceIDs {
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }),
                  let settings = try? store.resolvedSettings(for: workspaceID) else { continue }
            if !settings.namesTabsFromAgentSessions {
                clearAgentTitles(in: workspace)
            }
            let configuration = runtimeConfiguration(for: settings)
            for tab in workspace.allTabs {
                if let sessionID = tab.terminalSession?.id {
                    terminalSessions[sessionID]?.apply(runtimeConfiguration: configuration)
                    // Whether a conversation is resumed is a setting, and the server holds a copy.
                    syncServerRestoreCommand(tab: tab, workspaceID: workspaceID)
                    if !settings.restoresAgentSessions,
                       let notice = manualAgentRecoveryNotice(for: tab.terminalSession?.agentSession) {
                        dismissManualAgentRecoveryNotice(notice, sessionID: sessionID)
                    }
                }
                if let browserID = tab.browserSession?.id {
                    browserControllers[browserID]?.allowsLocalFileJavaScript = settings.allowsLocalFileJavaScript
                }
            }
        }
    }

    func newSessionWorkingDirectory(
        for workspaceID: WorkspaceID,
        activePaneFallback: URL? = nil
    ) throws -> URL {
        let settings = try store.resolvedSettings(for: workspaceID)
        switch settings.newSessionWorkingDirectory {
        case .home:
            return FileManager.default.homeDirectoryForCurrentUser
        case .custom(let directory):
            return validDirectory(directory) ?? FileManager.default.homeDirectoryForCurrentUser
        case .activePane:
            guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            return activeTerminalDirectory(in: workspace)
                ?? activePaneFallback.flatMap(validDirectory)
                ?? FileManager.default.homeDirectoryForCurrentUser
        }
    }

    private func activeTerminalDirectory(in workspace: Workspace) -> URL? {
        if let focusedDirectory = workspace.selectedTab?.terminalSession?.workingDirectory,
           let validFocusedDirectory = validDirectory(focusedDirectory) {
            return validFocusedDirectory
        }

        return workspace.allTabs.lazy
            .compactMap(\.terminalSession?.workingDirectory)
            .compactMap(validDirectory)
            .first
    }

    func validDirectory(_ directory: URL) -> URL? {
        let standardizedDirectory = directory.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: standardizedDirectory.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else { return nil }
        return standardizedDirectory
    }

    private func shellURL(for shell: TerminalShell) -> URL {
        guard case .custom(let path) = shell else {
            return TerminalSessionConfiguration.loginShellURL()
        }
        let expandedPath = NSString(string: path.trimmingCharacters(in: .whitespacesAndNewlines))
            .expandingTildeInPath
        guard expandedPath.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: expandedPath) else {
            return TerminalSessionConfiguration.loginShellURL()
        }
        return URL(fileURLWithPath: expandedPath).standardizedFileURL
    }

    func runtimeConfiguration(for settings: TerminalPreferences) -> MyTermPlatform.TerminalRuntimeConfiguration {
        MyTermPlatform.TerminalRuntimeConfiguration(
            fontName: settings.fontPostScriptName,
            fontSize: settings.fontSize,
            appearance: terminalAppearance(for: settings),
            scrollbackLines: settings.scrollbackLines,
            optionAsMeta: settings.optionAsMeta,
            emacsWordSelectionEnabled: settings.lineEditingMode == .emacs,
            gpuRendering: settings.gpuRendering
        )
    }

    private func terminalAppearance(for settings: TerminalPreferences) -> MyTermPlatform.TerminalAppearance {
        let colors: (foreground: MyTermPlatform.TerminalColor?, background: MyTermPlatform.TerminalColor?)
        switch settings.terminalTheme {
        case .solarizedLight:
            colors = (terminalColor(101, 123, 131), terminalColor(253, 246, 227))
        case .solarizedDark:
            colors = (terminalColor(131, 148, 150), terminalColor(0, 43, 54))
        case .basic:
            colors = basicTerminalColors(for: settings.terminalAppearance)
        case .system:
            switch settings.terminalAppearance {
            case .light, .dark:
                colors = basicTerminalColors(for: settings.terminalAppearance)
            case .system:
                colors = (nil, nil)
            }
        }
        return MyTermPlatform.TerminalAppearance(
            foreground: colors.foreground,
            background: colors.background,
            cursor: MyTermPlatform.TerminalCursorConfiguration(
                shape: platformCursorShape(settings.cursorShape),
                blinks: settings.cursorBlink
            )
        )
    }

    private func basicTerminalColors(
        for appearance: MyTermCore.TerminalAppearance
    ) -> (foreground: MyTermPlatform.TerminalColor?, background: MyTermPlatform.TerminalColor?) {
        switch appearance {
        case .system:
            return (nil, nil)
        case .light:
            return (terminalColor(30, 30, 30), terminalColor(255, 255, 255))
        case .dark:
            return (terminalColor(235, 235, 235), terminalColor(20, 20, 20))
        }
    }

    private func platformCursorShape(
        _ shape: MyTermCore.TerminalCursorShape
    ) -> MyTermPlatform.TerminalCursorShape {
        switch shape {
        case .block: .block
        case .beam: .bar
        case .underline: .underline
        }
    }

    private func terminalColor(_ red: UInt16, _ green: UInt16, _ blue: UInt16) -> MyTermPlatform.TerminalColor {
        MyTermPlatform.TerminalColor(red: red * 257, green: green * 257, blue: blue * 257)
    }

    private func defaultTitle(for tab: Tab) -> String {
        tab.automaticDisplayTitle
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func sshCommand(for url: URL) -> String? {
        guard let rawHost = url.host, !rawHost.isEmpty else { return nil }
        let host = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        let decodedUser = url.user
        let target = decodedUser.map { "\($0)@\(host)" } ?? host
        var arguments = [String]()
        if let port = url.port {
            arguments.append(contentsOf: ["-p", String(port)])
        }
        arguments.append(target)
        return "ssh " + arguments.map(shellQuote).joined(separator: " ")
    }

    /// Decide whether quitting may proceed, confirming when an update is running or active processes would be terminated.
    func shouldTerminateApplication() -> Bool {
        if updates.isPreparingRestart {
            updateRestartError = "Verifying the prepared update before restart. Please wait for verification to finish."
            return false
        }
        if isRestartingAfterUpdate { return true }
        if updates.installation == .running {
            return confirmClose(
                processNames: ["Update"],
                title: "Quit While Updating?",
                confirmButtonTitle: "Quit Anyway",
                informativeText: "An update is in progress. Quitting closes the update dialog; an external installer may continue in the background. Reopen myterm to check the installed version."
            )
        }
        return confirmClose(
            processNames: store.workspaces.flatMap { workspace in
                workspace.allTabs.flatMap { tab -> [String] in
                    guard let id = tab.terminalSession?.id,
                          terminalSessions[id]?.survivesApplicationTermination != true else { return [] }
                    return activeProcessNames(in: tab)
                }
            },
            title: "Quit MyTerm?",
            confirmButtonTitle: "Quit"
        )
    }

    private func activeProcessNames(for paneID: PaneID, in tab: Tab) -> [String] {
        guard tab.paneID == paneID,
              let session = tab.terminalSession,
              let processName = terminalSessions[session.id]?.activeForegroundProcessName else {
            return []
        }
        return [processName]
    }

    private func activeProcessNames(in tab: Tab) -> [String] {
        guard let sessionID = tab.terminalSession?.id,
              let processName = terminalSessions[sessionID]?.activeForegroundProcessName else { return [] }
        return [processName]
    }

    private func confirmTerminalClose(tabs: [Tab], title: String, confirmButtonTitle: String) -> Bool {
        confirmClose(
            processNames: tabs.flatMap(activeProcessNames(in:)),
            title: title,
            confirmButtonTitle: confirmButtonTitle,
            hasUnverifiedTerminals: tabs.contains(where: hasUnverifiedSavedShell(in:))
        )
    }

    private func hasUnverifiedSavedShell(in tab: Tab) -> Bool {
        #if DEBUG || MYTERM_RUST_WORKSPACES
        guard let sessionID = tab.terminalSession?.id,
              let rustEngine = terminalEngine as? LocalRustWorkspaceTerminalEngine else { return false }
        if let process = terminalSessions[sessionID] as? SwiftTermTerminalSession,
           process.isRunning || process.rustRecovery?.action == .startNewShell {
            return false
        }
        // Closing can stop a server-owned shell even when this pane has
        // no runtime object. A saved selection only establishes the identity.
        do {
            return try rustEngine.hasSavedSelection(paneID: sessionID.rawValue)
                || PersistentTerminalRuntime.hasActiveOwner(identifier: sessionID.rawValue, directory: terminalContinuityDirectory)
        } catch { return true }
        #else
        return false
        #endif
    }

    private func confirmClose(
        processNames: [String],
        title: String,
        confirmButtonTitle: String,
        informativeText: String? = nil,
        hasUnverifiedTerminals: Bool = false
    ) -> Bool {
        guard !processNames.isEmpty || hasUnverifiedTerminals else { return true }
        return confirmClosingActiveProcesses(
            ActiveProcessClosePrompt(
                title: title,
                confirmButtonTitle: confirmButtonTitle,
                processNames: processNames,
                informativeText: informativeText,
                hasUnverifiedTerminals: hasUnverifiedTerminals
            )
        )
    }

    private static func presentActiveProcessClosePrompt(_ prompt: ActiveProcessClosePrompt) -> Bool {
        let groupedNames = Dictionary(grouping: prompt.processNames, by: { $0 })
            .map { name, occurrences in
                occurrences.count == 1 ? name : "\(name) (\(occurrences.count))"
            }
            .sorted()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        var detail = [String]()
        if let informativeText = prompt.informativeText {
            detail.append(informativeText)
        } else if !groupedNames.isEmpty {
            let multiple = prompt.processNames.count > 1
            detail.append("The following process\(multiple ? "es are" : " is") still running: \(groupedNames.joined(separator: ", ")). Closing will terminate \(multiple ? "them" : "it").")
        }
        if prompt.hasUnverifiedTerminals {
            detail.append("Foreground activity could not be verified for every saved terminal. Closing will stop any of their shells that are still running.")
        }
        alert.informativeText = detail.joined(separator: "\n\n")
        alert.addButton(withTitle: prompt.confirmButtonTitle)
        alert.buttons.first?.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    func perform(_ action: () throws -> Void) {
        let previousWorkspace = store.selectedWorkspace
        let revisionBefore = store.viewRevision
        do {
            try action()
            rememberDepartingTerminal(in: previousWorkspace)
            recordTerminalSelection(departing: previousWorkspace)
            // Every view that reads the store re-evaluates on a bump, so only a change a view could
            // show earns one. A repeated working directory or a captured snapshot does not.
            if store.viewRevision != revisionBefore { stateVersion += 1 }
        } catch {
            present(error)
        }
    }

    /// Stamp the terminal the user left and the one they arrived at, so the next launch starts them first.
    private func recordTerminalSelection(departing previous: Workspace?) {
        let departed = previous?.selectedTab?.terminalSession?.id
        let arrived = store.selectedWorkspace.selectedTab?.terminalSession?.id
        guard departed != arrived else { return }
        recordTerminalActivity([departed, arrived].compactMap { $0 })
    }

    func recordTerminalActivity(_ sessionIDs: [TerminalSessionID]) {
        let now = Date()
        var changed = false
        for sessionID in sessionIDs where terminalActivity.record(sessionID, at: now) { changed = true }
        guard changed, !store.isPersistenceSuspended else { return }
        do {
            try JSONEncoder().encode(terminalActivity).write(to: terminalActivityURL, options: .atomic)
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "terminal-activity")
                .notice("Could not save when terminals were last used: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func rememberDepartingTerminal(in previous: Workspace?) {
        guard let previous, let tab = previous.selectedTab, tab.terminalSession != nil,
              lastFocusedTerminalTabs[previous.id] != tab.id,
              let current = store.workspaces.first(where: { $0.id == previous.id }),
              current.selectedTabID != tab.id || store.selectedWorkspaceID != previous.id,
              current.groupID(containing: tab.id) != nil else { return }
        lastFocusedTerminalTabs[previous.id] = tab.id
        guard !store.isPersistenceSuspended else { return }
        do {
            try JSONEncoder().encode(lastFocusedTerminalTabs).write(to: terminalStatusFocusURL, options: .atomic)
        } catch {
            Logger(subsystem: "com.gordonbeeming.myterm", category: "workspace-focus")
                .notice("Could not save the remembered terminal selection: \(error.localizedDescription, privacy: .private)")
        }
    }

    @discardableResult
    func performCompanionMutation<Value>(_ action: () throws -> Value) throws -> Value {
        let revisionBefore = store.viewRevision
        let value = try action()
        if store.viewRevision != revisionBefore { stateVersion += 1 }
        return value
    }

    func createCompanionWorkspace(title: String?, folderID: WorkspaceFolderID?,
                                  sourceWorkspaceID: WorkspaceID? = nil) throws -> WorkspaceID {
        let sourceWorkspace: Workspace?
        if let sourceWorkspaceID {
            guard let source = store.workspaces.first(where: { $0.id == sourceWorkspaceID }) else {
                throw CompanionCommandError.wrongTarget
            }
            sourceWorkspace = source
        } else { sourceWorkspace = nil }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? nextWorkspaceTitle()
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else {
            throw CompanionCommandError.invalidPayload
        }
        return try performCompanionMutation {
            let activeDirectory = sourceWorkspace.flatMap { activeTerminalDirectory(in: $0) }
            let workspaceID = try store.createWorkspace(
                title: trimmed,
                folderID: folderID ?? sourceWorkspace?.folderID,
                selectsCreatedWorkspace: false
            )
            guard let created = store.workspaces.first(where: { $0.id == workspaceID }) else {
                throw AppModelError.workspaceUnavailable(workspaceID)
            }
            let directory = try newSessionWorkingDirectory(
                for: workspaceID,
                activePaneFallback: activeDirectory
            )
            for group in created.orderedGroups {
                for tab in group.tabs where tab.terminalSession?.workingDirectory == nil {
                    try store.updateTerminalWorkingDirectory(
                        workspaceID: workspaceID,
                        tabGroupID: group.id,
                        tabID: tab.id,
                        workingDirectory: directory
                    )
                }
            }
            if let workspace = store.workspaces.first(where: { $0.id == workspaceID }) {
                restoreRuntimeObjects(in: workspace)
            }
            return workspaceID
        }
    }

    func createCompanionTab(
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        payload: RemoteTabCreatePayload
    ) throws -> TabID {
        try performCompanionMutation {
            let tabID: TabID
            switch payload.kind {
            case .conversation:
                let settings = try store.resolvedSettings(for: workspaceID)
                let source = store.workspaces.first { $0.id == workspaceID }?.group(id: groupID)?.selectedTab
                guard let content = try newConversationContent(
                    settings: settings, workspaceID: workspaceID,
                    baseFolder: { try conversationBaseFolder(from: source, in: workspaceID) }) else {
                    throw CompanionCommandError.conversationsUnavailable
                }
                tabID = try store.addTab(
                    to: workspaceID, tabGroupID: groupID, content: content, selectsCreatedTab: false)
            case .terminal:
                let directory = try newSessionWorkingDirectory(for: workspaceID)
                tabID = try store.addTerminalTab(
                    to: workspaceID,
                    tabGroupID: groupID,
                    workingDirectory: directory,
                    selectsCreatedTab: false
                )
            case .browser:
                // A companion asking for a browser tab without naming a page is not an error: the
                // Mac's own new-tab command has no page in mind either and opens the same start
                // page. Only a URL this app will not render is rejected, and an unusable start
                // page is this app's problem rather than something wrong with the command, so it
                // is reported as itself instead of as a bad payload.
                let url: URL
                if let requested = payload.url { url = requested }
                else if let fallback = Self.browserStartPage { url = fallback }
                else { throw AppModelError.defaultBrowserURLInvalid }
                guard ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else {
                    throw CompanionCommandError.invalidPayload
                }
                guard let target = store.workspaces.first(where: { $0.id == workspaceID }) else {
                    throw AppModelError.workspaceUnavailable(workspaceID)
                }
                // Resolved here rather than left to controller restoration, which skips any
                // workspace the Mac does not have selected. With no profile the renderer falls back
                // to a store that keeps nothing, so the configured data scope is ignored and the
                // tab opens without cookies: a site that was signed in asks for a login again.
                let settings = try store.resolvedSettings(for: workspaceID)
                tabID = try store.addBrowserTab(
                    to: workspaceID,
                    tabGroupID: groupID,
                    url: url,
                    profile: browserDataProfileResolver.resolve(
                        scope: settings.browserDataScope,
                        workspace: target
                    ),
                    selectsCreatedTab: false
                )
            }
            if let workspace = store.workspaces.first(where: { $0.id == workspaceID }) {
                restoreRuntimeObjects(in: workspace)
            }
            return tabID
        }
    }

    private func workspaceForCompanionClose(_ workspaceID: WorkspaceID, confirmed: Bool) throws -> Workspace {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            throw AppModelError.workspaceUnavailable(workspaceID)
        }
        guard confirmed || companionCloseProcessNames(in: workspace.allTabs).isEmpty else {
            throw CompanionCommandError.activeProcessRequiresDesktopConfirmation
        }
        return workspace
    }

    func closeCompanionWorkspace(_ workspaceID: WorkspaceID, confirmedActiveProcesses: Bool = false) throws {
        let workspace = try workspaceForCompanionClose(workspaceID, confirmed: confirmedActiveProcesses)
        try performCompanionMutation { try closeWorkspace(workspace, reason: .workspaceClosedFromCompanion) }
    }

    func closeCompanionWorkspaceAwaitingTerminalStop(
        _ workspaceID: WorkspaceID,
        confirmedActiveProcesses: Bool = false
    ) async throws {
        let workspace = try workspaceForCompanionClose(workspaceID, confirmed: confirmedActiveProcesses)
        try await stopRustTerminalsBeforeClosing(workspace.allTabs)
        try performCompanionMutation { try closeWorkspace(workspace, reason: .workspaceClosedFromCompanion) }
    }

    private func tabForCompanionClose(workspaceID: WorkspaceID, groupID: TabGroupID, tabID: TabID,
                                      confirmed: Bool) throws -> Tab {
        guard let tab = tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID) else {
            throw AppModelError.tabUnavailable(tabID)
        }
        guard confirmed || companionCloseProcessNames(in: [tab]).isEmpty else {
            throw CompanionCommandError.activeProcessRequiresDesktopConfirmation
        }
        return tab
    }

    func closeCompanionTab(
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        confirmedActiveProcesses: Bool = false
    ) throws {
        _ = try tabForCompanionClose(workspaceID: workspaceID, groupID: groupID, tabID: tabID,
                                     confirmed: confirmedActiveProcesses)
        try performCompanionMutation {
            try closeTab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
                         reason: .tabClosedFromCompanion)
        }
    }

    func closeCompanionTabAwaitingTerminalStop(
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID,
        confirmedActiveProcesses: Bool = false
    ) async throws {
        let tab = try tabForCompanionClose(workspaceID: workspaceID, groupID: groupID, tabID: tabID,
                                           confirmed: confirmedActiveProcesses)
        try await stopRustTerminalsBeforeClosing([tab])
        try performCompanionMutation {
            try validateTabForClose(tab, workspaceID: workspaceID, groupID: groupID)
            try closeTab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID,
                         reason: .tabClosedFromCompanion)
        }
    }

    func companionTerminalSession(_ sessionID: TerminalSessionID) -> (any TerminalRemoteSession)? {
        terminalSessions[sessionID] as? any TerminalRemoteSession
    }

    func companionWorkspaceProcessNames(_ workspaceID: WorkspaceID) throws -> [String] {
        guard let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else {
            throw AppModelError.workspaceUnavailable(workspaceID)
        }
        return companionCloseProcessNames(in: workspace.allTabs)
    }

    func companionTabProcessInfo(
        workspaceID: WorkspaceID,
        groupID: TabGroupID,
        tabID: TabID
    ) throws -> (processNames: [String], sessionID: TerminalSessionID?) {
        guard let tab = tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID) else {
            throw AppModelError.tabUnavailable(tabID)
        }
        return (companionCloseProcessNames(in: [tab]), tab.terminalSession?.id)
    }

    private func companionCloseProcessNames(in tabs: [Tab]) -> [String] {
        tabs.flatMap { tab in
            if hasUnverifiedSavedShell(in: tab) {
                return ["Saved terminal shell (foreground activity unknown)"]
            }
            return activeProcessNames(in: tab)
        }
    }

    func moveCompanionTab(
        workspaceID: WorkspaceID,
        sourceGroupID: TabGroupID,
        tabID: TabID,
        destinationGroupID: TabGroupID,
        index: Int?
    ) throws {
        try performCompanionMutation {
            if let failure = stoppingTerminalMovementFailure(workspaceID: workspaceID, groupID: sourceGroupID, tabID: tabID) {
                throw failure
            }
            _ = try store.moveTab(
                workspaceID: workspaceID,
                sourceTabGroupID: sourceGroupID,
                tabID: tabID,
                to: destinationGroupID,
                at: index,
                selectsMovedTab: false
            )
            guard let moved = tab(
                workspaceID: workspaceID,
                tabGroupID: destinationGroupID,
                tabID: tabID
            ) else { throw AppModelError.tabUnavailable(tabID) }
            rebindRuntimeCallbacks(for: moved, workspaceID: workspaceID, tabGroupID: destinationGroupID)
        }
    }

    @discardableResult
    func splitCompanionTab(
        workspaceID: WorkspaceID,
        sourceGroupID: TabGroupID,
        tabID: TabID,
        targetGroupID: TabGroupID,
        edge: PaneEdge
    ) throws -> TabGroupID {
        try performCompanionMutation {
            if let failure = stoppingTerminalMovementFailure(workspaceID: workspaceID, groupID: sourceGroupID, tabID: tabID) {
                throw failure
            }
            guard let created = try store.moveTabToNewGroup(
                workspaceID: workspaceID,
                sourceTabGroupID: sourceGroupID,
                tabID: tabID,
                beside: targetGroupID,
                edge: edge,
                selectsMovedTab: false
            ) else { throw CompanionCommandError.invalidPayload }
            guard let moved = tab(workspaceID: workspaceID, tabGroupID: created, tabID: tabID) else {
                throw AppModelError.tabUnavailable(tabID)
            }
            rebindRuntimeCallbacks(for: moved, workspaceID: workspaceID, tabGroupID: created)
            return created
        }
    }

    private func stoppingTerminalMovementFailure(workspaceID: WorkspaceID, groupID: TabGroupID,
                                                  tabID: TabID) -> TerminalSessionFailure? {
        guard let id = tab(workspaceID: workspaceID, tabGroupID: groupID, tabID: tabID)?.terminalSession?.id,
              rustTerminalsStopping.contains(id) else { return nil }
        return TerminalSessionFailure(message: "Wait for the terminal to finish updating, then move the tab.")
    }

    func applyCompanionSettings(_ payload: RemoteSettingsUpdatePayload) throws {
        let reset = Set(payload.reset)
        guard reset.count == payload.reset.count,
              !reset.contains(where: { companionPatch(payload.patch, contains: $0) }) else {
            throw CompanionCommandError.invalidPayload
        }
        try performCompanionMutation {
            switch payload.scope {
            case .global:
                guard reset.isEmpty else { throw CompanionCommandError.invalidPayload }
                try store.updateGlobalSettings { $0 = payload.patch.applying(to: $0) }
                applyResolvedRuntimeSettings(to: Set(store.workspaces.map(\.id)))
            case .folder(let folderID):
                guard store.folders.contains(where: { $0.id == folderID }) else {
                    throw CompanionCommandError.wrongTarget
                }
                try store.updateFolderSettings(folderID) { overrides in
                    mergeCompanionPatch(payload.patch, reset: reset, into: &overrides)
                }
                applyResolvedRuntimeSettings(to: workspaceIDs(in: folderID))
            case .workspace(let workspaceID):
                guard store.workspaces.contains(where: { $0.id == workspaceID }) else {
                    throw CompanionCommandError.wrongTarget
                }
                try store.updateWorkspaceSettings(workspaceID) { overrides in
                    mergeCompanionPatch(payload.patch, reset: reset, into: &overrides)
                }
                applyResolvedRuntimeSettings(to: [workspaceID])
            }
        }
    }

    private func companionPatch(
        _ patch: TerminalPreferencesOverrides,
        contains field: RemoteSettingField
    ) -> Bool {
        switch field {
        case .browserDataScope: patch.browserDataScope != nil
        case .webLinkDestination: patch.webLinkDestination != nil
        case .webLinkRules: patch.webLinkRules != nil
        case .textFileOpenCommand: patch.textFileOpenCommand != nil
        case .nativeTextFilePatterns: patch.nativeTextFilePatterns != nil
        case .browserFilePatterns: patch.browserFilePatterns != nil
        case .allowsLocalFileJavaScript: patch.allowsLocalFileJavaScript != nil
        case .sharesBrowserSignInsWithCompanion: patch.sharesBrowserSignInsWithCompanion != nil
        case .companionBrowserMode, .compactSidebar: false
        case .fontPostScriptName: patch.fontPostScriptName != nil
        case .fontSize: patch.fontSize != nil
        case .terminalAppearance: patch.terminalAppearance != nil
        case .terminalTheme: patch.terminalTheme != nil
        case .shell: patch.shell != nil
        case .newSessionWorkingDirectory: patch.newSessionWorkingDirectory != nil
        case .scrollbackLines: patch.scrollbackLines != nil
        case .cursorShape: patch.cursorShape != nil
        case .cursorBlink: patch.cursorBlink != nil
        case .optionAsMeta: patch.optionAsMeta != nil
        case .lineEditingMode: patch.lineEditingMode != nil
        }
    }

    private func mergeCompanionPatch(
        _ patch: TerminalPreferencesOverrides,
        reset: Set<RemoteSettingField>,
        into overrides: inout TerminalPreferencesOverrides
    ) {
        if let value = patch.browserDataScope { overrides.browserDataScope = value }
        if let value = patch.webLinkDestination { overrides.webLinkDestination = value }
        if let value = patch.webLinkRules { overrides.webLinkRules = value }
        if let value = patch.textFileOpenCommand { overrides.textFileOpenCommand = value }
        if let value = patch.nativeTextFilePatterns { overrides.nativeTextFilePatterns = value }
        if let value = patch.browserFilePatterns { overrides.browserFilePatterns = value }
        if let value = patch.allowsLocalFileJavaScript { overrides.allowsLocalFileJavaScript = value }
        if let value = patch.sharesBrowserSignInsWithCompanion {
            overrides.sharesBrowserSignInsWithCompanion = value
        }
        if let value = patch.fontPostScriptName { overrides.fontPostScriptName = value }
        if let value = patch.fontSize { overrides.fontSize = value }
        if let value = patch.terminalAppearance { overrides.terminalAppearance = value }
        if let value = patch.terminalTheme { overrides.terminalTheme = value }
        if let value = patch.shell { overrides.shell = value }
        if let value = patch.newSessionWorkingDirectory { overrides.newSessionWorkingDirectory = value }
        if let value = patch.scrollbackLines { overrides.scrollbackLines = value }
        if let value = patch.cursorShape { overrides.cursorShape = value }
        if let value = patch.cursorBlink { overrides.cursorBlink = value }
        if let value = patch.optionAsMeta { overrides.optionAsMeta = value }
        if let value = patch.lineEditingMode { overrides.lineEditingMode = value }

        for field in reset {
            switch field {
            case .browserDataScope: overrides.browserDataScope = nil
            case .webLinkDestination: overrides.webLinkDestination = nil
            case .webLinkRules: overrides.webLinkRules = nil
            case .textFileOpenCommand: overrides.textFileOpenCommand = nil
            case .nativeTextFilePatterns: overrides.nativeTextFilePatterns = nil
            case .browserFilePatterns: overrides.browserFilePatterns = nil
            case .allowsLocalFileJavaScript: overrides.allowsLocalFileJavaScript = nil
            case .sharesBrowserSignInsWithCompanion: overrides.sharesBrowserSignInsWithCompanion = nil
            case .companionBrowserMode, .compactSidebar: break
            case .fontPostScriptName: overrides.fontPostScriptName = nil
            case .fontSize: overrides.fontSize = nil
            case .terminalAppearance: overrides.terminalAppearance = nil
            case .terminalTheme: overrides.terminalTheme = nil
            case .shell: overrides.shell = nil
            case .newSessionWorkingDirectory: overrides.newSessionWorkingDirectory = nil
            case .scrollbackLines: overrides.scrollbackLines = nil
            case .cursorShape: overrides.cursorShape = nil
            case .cursorBlink: overrides.cursorBlink = nil
            case .optionAsMeta: overrides.optionAsMeta = nil
            case .lineEditingMode: overrides.lineEditingMode = nil
            }
        }
    }

    private func present(_ error: Error) {
        errorDescription = error.localizedDescription
    }

    func dismissError() {
        errorDescription = nil
    }

    func presentTerminalNotice(_ message: String, kind: TerminalPaneNotice.Kind, sessionID: TerminalSessionID) {
        var combined = message
        if let recovery = enabledManualAgentRecoveryNotice(for: sessionID), !message.hasSuffix(recovery) {
            combined += "\n" + recovery
        }
        terminalNotices[sessionID] = TerminalPaneNotice(message: combined, kind: kind)
    }

    func dismissManualAgentRecoveryNotice(_ notice: String, sessionID: TerminalSessionID) {
        guard let current = terminalNotices[sessionID] else { return }
        if current.message == notice {
            dismissTerminalNotice(sessionID: sessionID)
        } else if current.message.hasSuffix("\n" + notice) {
            terminalNotices[sessionID] = TerminalPaneNotice(
                message: String(current.message.dropLast(notice.count + 1)), kind: current.kind
            )
        }
    }

    private func scheduleReconnectNotice(_ message: String, sessionID: TerminalSessionID) {
        cancelReconnectNotice(sessionID: sessionID)
        let delay = reconnectNoticeDelay
        reconnectNoticeTasks[sessionID] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            // The pane may have come back, ended or been removed while this waited.
            guard let self, !Task.isCancelled else { return }
            self.reconnectNoticeTasks.removeValue(forKey: sessionID)
            guard let process = self.terminalSessions[sessionID], !process.isTransportAttached else { return }
            self.presentTerminalNotice(message, kind: .reconnecting, sessionID: sessionID)
        }
    }

    private func cancelReconnectNotice(sessionID: TerminalSessionID) {
        reconnectNoticeTasks.removeValue(forKey: sessionID)?.cancel()
    }

    func dismissTerminalNotice(sessionID: TerminalSessionID) {
        terminalNotices.removeValue(forKey: sessionID)
    }

    /// Whether a pane in the workspace has a problem of its own, so the sidebar can point at it
    /// while another workspace is open.
    func hasTerminalNotice(inWorkspace workspaceID: WorkspaceID) -> Bool {
        guard !terminalNotices.isEmpty,
              let workspace = store.workspaces.first(where: { $0.id == workspaceID }) else { return false }
        return workspace.allTabs.contains { tab in
            tab.terminalSession.map { terminalNotices[$0.id]?.kind == .error } ?? false
        }
    }

    func dismissRecoveryNotice() {
        recoveryNotice = nil
    }
}

struct TerminalPaneNotice: Equatable {
    enum Kind: Equatable { case error, notice, reconnecting }
    let message: String
    let kind: Kind
}

enum AppModelError: LocalizedError {
    case applicationSupportUnavailable
    case defaultBrowserURLInvalid
    case workspaceUnavailable(WorkspaceID)
    case tabUnavailable(TabID)
    case terminalUnavailable(TerminalSessionID)
    case browserUnavailable(BrowserSessionID)
    case browserTabRequired(TabID)
    case terminalEngineUnavailable
    case noSelectedTab
    case noFocusedTerminal(TabID)
    case noFocusedTerminalTab
    case folderUnavailable(String)
    case fileUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .applicationSupportUnavailable: "Application Support is unavailable."
        case .defaultBrowserURLInvalid: "The default browser URL is invalid."
        case .workspaceUnavailable(let id): "Workspace \(id) is unavailable."
        case .tabUnavailable(let id): "Tab \(id) is unavailable."
        case .terminalUnavailable(let id): "Terminal \(id) is unavailable."
        case .browserUnavailable(let id): "Browser \(id) is unavailable."
        case .browserTabRequired(let id): "Tab \(id) is not a browser tab."
        case .terminalEngineUnavailable: "The terminal engine is unavailable."
        case .noSelectedTab: "There is no selected tab."
        case .noFocusedTerminal(let id): "Tab \(id) has no focused pane."
        case .noFocusedTerminalTab: "Select a pane before splitting it."
        case .folderUnavailable(let path): "The folder \(path) no longer exists."
        case .fileUnavailable(let path): "The file \(path) no longer exists."
        }
    }
}

/// Why the app stopped a terminal. Logged so a hung-up shell can be traced to the action behind it.
enum TerminalStopReason: String {
    case paneClosed = "pane closed"
    case tabClosed = "tab closed"
    case tabClosedFromCompanion = "tab closed from Companion"
    case workspaceDeleted = "workspace deleted"
    case workspaceClosedFromCompanion = "workspace closed from Companion"
    case workspaceRemovedWithLastTab = "workspace removed with its last tab"
    case restoreFailed = "restored agent state could not be saved"
    case allSessionsTerminated = "all terminal sessions stopped"
}
