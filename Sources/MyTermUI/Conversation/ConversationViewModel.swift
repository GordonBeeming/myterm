import Foundation
import MyTermCore
import Observation

/// A folder the person has worked in from this workspace, offered again in the project picker.
public struct ConversationUsedFolder: Hashable, Sendable, Identifiable {
    public var path: String
    public var lastUsed: Date?

    public var id: String { path }
    public var name: String { ConversationWording.folderName(path) }

    public init(path: String, lastUsed: Date? = nil) {
        self.path = path
        self.lastUsed = lastUsed
    }
}

/// What the person chose for a new conversation. A field left nil follows the server's default,
/// so a host that remembers these only pins what was actually picked.
public struct ConversationPicks: Codable, Hashable, Sendable {
    public var agent: ConversationAgent?
    public var profile: String?
    public var model: String?
    public var reasoning: String?
    public var permissions: ConversationPermissions?
    /// The folder to work in; nil stays in the workspace folder.
    public var project: String?
    public var worktree: Bool?

    public init(agent: ConversationAgent? = nil, profile: String? = nil, model: String? = nil,
                reasoning: String? = nil, permissions: ConversationPermissions? = nil, project: String? = nil,
                worktree: Bool? = nil) {
        self.agent = agent
        self.profile = profile
        self.model = model
        self.reasoning = reasoning
        self.permissions = permissions
        self.project = project
        self.worktree = worktree
    }
}

public struct ConversationChip: Hashable, Identifiable, Sendable {
    public enum Kind: String, Sendable {
        case identity, agent, profile, model, reasoning, permissions
    }

    public var kind: Kind
    public var value: String
    /// Shown before the value where the value alone would not say what it is.
    public var caption: String?
    /// Empty for a label.
    public var choices: [ConversationChoice]
    public var selected: String?
    /// Set where what a choice means depends on the agent.
    public var agent: ConversationAgent?

    public var id: Kind { kind }
    public var isPicker: Bool { !choices.isEmpty }
    /// The agent is running with no sandbox, which should not look like any other choice.
    public var isWarning: Bool { kind == .permissions && selected == ConversationPermissions.full.value }

    public var accessibilityLabel: String {
        var label = "\(caption ?? kind.rawValue.capitalized): \(value)"
        if kind == .permissions, let selected,
           let caption = ConversationWording.permissionsCaption(ConversationPermissions(selected), agent: agent) {
            label += ", \(caption)"
        }
        return label
    }
}

public enum ConversationPickerRow: Hashable, Sendable, Identifiable {
    case folder(path: String, name: String, isRepository: Bool, branch: String?)
    case used(ConversationUsedFolder)
    case elsewhere
    case workspace

    public var id: String {
        switch self {
        case .folder(let path, _, _, _): "folder:\(path)"
        case .used(let folder): "used:\(folder.path)"
        case .elsewhere: "elsewhere"
        case .workspace: "workspace"
        }
    }
}

public struct ConversationArtifactGroup: Hashable, Sendable, Identifiable {
    public var title: String
    public var artifacts: [ConversationArtifact]
    public var id: String { title }
}

/// What the line above the composer says, when there is something to say.
public enum ConversationStateLine: Equatable, Sendable {
    case connection(String)
    case state(ConversationState)
}

/// One conversation pane's state: the conversation (or the one about to be created), the draft,
/// what is open on screen, and the actions. The host app keeps it for as long as the pane exists.
@MainActor
@Observable
public final class ConversationViewModel {
    public let session: ConversationSession
    /// nil until the first message creates the conversation.
    public private(set) var conversationID: String?
    public let baseFolder: String
    public var serverName: String
    public var usedFolders: [ConversationUsedFolder]

    /// Open the agent's pages as they arrive, not only when the person presses Open.
    public var autoOpensAgentPages = false
    /// Whether this device can reach a URL; a page on the server's own loopback may not be.
    @ObservationIgnored public var canOpen: @MainActor (URL) -> Bool
    /// What the app can show only by asking the server for it. Such a page opens when the person
    /// asks and never by itself, because it becomes a tab that every device sees.
    @ObservationIgnored public var opensOnServer: @MainActor (URL) -> Bool = { _ in false }
    func offersToOpen(_ url: URL) -> Bool { canOpen(url) || opensOnServer(url) }
    /// `replacing` is the conversation the new one takes over from, when the server turned down the
    /// first message of an earlier one, so whatever shows that one can move over.
    @ObservationIgnored public var onConversationCreated: (@MainActor (ConversationSummary, _ replacing: String?) -> Void)?
    /// Set when the host shows an existing conversation somewhere else, e.g. in its own tab.
    @ObservationIgnored public var onOpenExisting: (@MainActor (ConversationSummary) -> Void)?
    @ObservationIgnored public var onPicksChanged: (@MainActor (ConversationPicks) -> Void)?
    /// The person moved the new conversation to another project; nil is the workspace folder.
    @ObservationIgnored public var onProjectChanged: (@MainActor (String?) -> Void)?
    /// The first message went out from this folder with these choices, for a host that remembers
    /// them. Not called when the server turned the message down.
    @ObservationIgnored public var onChoicesUsed: (@MainActor (_ folder: String, ConversationPicks) -> Void)?
    public var openTerminal: (@MainActor () -> Void)?
    /// Set by a host that can open a terminal beside the conversation, at an absolute folder path.
    public var openTerminalInFolder: (@MainActor (String) -> Void)?
    /// Set by a host that can show a file the agent made, at its absolute path on the server. The
    /// path comes from agent output, so the host must only ever view it, never run it.
    public var openFile: (@MainActor (String) -> Void)?
    /// Set by a host that handles every kind of address a person clicks, without handing the
    /// others to the system to launch. Pages the agent opens stay limited to web and file.
    public var handlesAnyLink = false
    public var checkForServerUpdate: (@MainActor () -> Void)?
    /// Set by the host when the server is too old to speak the conversation protocol at all.
    public var serverNeedsUpdate = false
    /// The host app's own settings for a new conversation with this agent.
    @ObservationIgnored public var settingsDefaults: @MainActor (ConversationAgent) -> ConversationStartingChoices = { _ in
        ConversationStartingChoices()
    }
    /// Whether the server runs a setup script, whose defaults then win over the settings.
    @ObservationIgnored public var usesSetupScript: @MainActor () -> Bool = { false }

    @ObservationIgnored private let openURLAction: @MainActor (URL, Bool) -> Void
    @ObservationIgnored private let pickFolderElsewhereAction: @MainActor () async -> String?
    @ObservationIgnored private let rememberedChoices: @MainActor (_ folder: String) -> ConversationPicks

    /// The person's setting: "/" also reaches the skills of an agent that names them another way.
    public var unifiedSkillTrigger = false
    /// A message waiting for the skill list it has to be translated with.
    public internal(set) var heldMessage: String?
    /// The send waiting on a held message, until the list arrives or the person decides.
    @ObservationIgnored var heldRelease: CheckedContinuation<ConversationHeldOutcome, Never>?

    /// The host has let go of this model, so nothing more can be delivered through it.
    @ObservationIgnored var isShutDown = false
    /// The person closed the tab, so a conversation that was still being started for it must not run.
    @ObservationIgnored var isTabClosed = false

    /// Which list the held message was waiting for, fixed when it was sent.
    @ObservationIgnored var heldKey: ConversationCatalogueKey?

    public var draft = "" {
        didSet { if draft != oldValue { composerTextMoved() } }
    }
    /// Where the composer's cursor is, in UTF-16 units. Nil, from a field that cannot say, is the end.
    public var caret: Int? {
        didSet { if caret != oldValue { composerCaretMoved() } }
    }
    /// For a field that cannot say where its cursor is: after an edit, a position set by an earlier
    /// insertion no longer means anything.
    func forgetCaret() { caret = nil }
    /// The cursor position the composer has to move to, after something was inserted.
    public internal(set) var caretRequest: ConversationCaretRequest?

    // Images pasted into the message; see ConversationViewModel+Images.
    /// Everything pasted since the last send, including what has since been deleted from the text.
    var attachedImages: [ConversationAttachedImage] = []
    /// Who holds an image now, for one still being copied when its message moved.
    @ObservationIgnored var imageHeirs: [UUID: ConversationViewModel] = [:]
    /// Set by a host on the same computer as the server, which can then take pasted images.
    @ObservationIgnored public var imageFiles: ConversationImageFiles?

    // The catalogue of commands and skills; see ConversationViewModel+Catalogue.
    var catalogue: ConversationCatalogue?
    var catalogueOwner: ConversationCatalogueKey?
    var catalogueFailure: String?
    @ObservationIgnored var runningCatalogue: (key: ConversationCatalogueKey, task: Task<Void, Never>)?
    @ObservationIgnored var catalogueBackoff: Duration = .milliseconds(500)
    var dismissedToken: Int?
    public internal(set) var suggestionIndex = 0
    public var isShowingCatalogueBrowser = false
    public var catalogueSearch = "" {
        didSet { browserSelection = nil }
    }
    public var catalogueKind: ConversationCatalogueEntryKind? {
        didSet { browserSelection = nil }
    }
    public var catalogueSource: ConversationSourceFilter? {
        didSet { browserSelection = nil }
    }
    public var browserSelection: String?

    // Questions asked together; see ConversationViewModel+Questions.
    var questionSteps: [String: Int] = [:]
    var lastChosenOptions: [String: String] = [:]
    /// What the person wants the agent to know about an option, by prompt and option.
    public var promptNotes: [String: [String: String]] = [:]
    private var choices: ConversationChoiceLayers
    public var picks: ConversationPicks { choices.picks }
    public private(set) var options: ConversationOptionsResult?
    public private(set) var optionsError: String?
    public internal(set) var actionError: String?
    public private(set) var isCreating = false
    /// When this pane first saw the turn in flight; the log does not say when it began.
    public private(set) var workingSince: Date?
    /// A message of this pane's has had neither an acknowledgement nor a failure yet.
    public private(set) var isSending = false
    /// The server turned down the first message, so the conversation made for it holds nothing.
    private var firstSendWasRefused = false
    public private(set) var openGroups: Set<String> = []
    /// MyTerm's own notes opened out to their full text.
    public private(set) var openNotes: Set<String> = []
    public private(set) var openItems: Set<String> = []
    public private(set) var rawItems: Set<String> = []
    public private(set) var expandedDetails: Set<String> = []
    public private(set) var isPinnedToBottom = true {
        didSet { if isPinnedToBottom != oldValue { reportReading() } }
    }
    /// Set by a host that keeps the model of a conversation nothing shows, for its unsent text.
    @ObservationIgnored public var isHidden = false {
        didSet { if isHidden != oldValue { reportReading() } }
    }
    @ObservationIgnored private let readerID = UUID()
    /// Whether the settings summary is open for changing; kept for this pane's lifetime only.
    public var isShowingSettings = false
    public var isShowingArtifacts = false {
        didSet { if !isShowingArtifacts { artifactSearch = "" } }
    }
    /// Keeps the transcript and composer to a column that is comfortable to read, instead of the
    /// width of the pane. The host app's setting.
    public var usesReadingWidth = false
    /// The width the person gave the artifacts panel, before it is fitted to the pane.
    public var artifactsWidth = Double(ConversationMetrics.sidePanel) {
        didSet { if artifactsWidth != oldValue { onArtifactsWidthChanged?(artifactsWidth) } }
    }
    /// For the host app to remember the width on this device.
    public var onArtifactsWidthChanged: ((Double) -> Void)?
    public var artifactSearch = ""
    /// Goes up each time the panel's search field is to take the cursor.
    public private(set) var artifactSearchFocusRequest = 0
    public var isShowingProjectPicker = false
    /// The kind of state line that was opened out, so it folds again when the state changes.
    var expandedStateKind: String?
    /// The state line's text as last measured too long for its place.
    private(set) var truncatedStateText: String?
    public private(set) var folders: ConversationFoldersResult?
    public private(set) var foldersError: String?
    public var folderFilter = ""
    /// The folder the picker is showing, which closing it chooses. Only a folder that listed gets here,
    /// except the choice the picker opened on.
    public private(set) var browsedFolder = ""
    public private(set) var highlightedRow = 0
    public private(set) var answeringPrompts: Set<String> = []
    /// Questions whose answers are on their way together, which nothing may change.
    var submittingPrompts: Set<String> = []
    public private(set) var promptErrors: [String: String] = [:]
    public private(set) var selectedOptions: [String: Set<String>] = [:]
    public var promptText: [String: String] = [:]

    @ObservationIgnored private var lastScrollOffset: CGFloat = 0
    @ObservationIgnored private var lastContentHeight: CGFloat = 0
    @ObservationIgnored private var lastViewportHeight: CGFloat = 0
    /// Where the transcript was when its height last changed.
    @ObservationIgnored private var offsetBeforeResize: CGFloat?
    @ObservationIgnored private var createRequestID = UUID().uuidString
    @ObservationIgnored private var pagesSeenThrough: Int?
    /// What `options` was fetched for.
    private var loadedOptionsKey: OptionsKey?
    @ObservationIgnored private var runningOptions: (key: OptionsKey, task: Task<Void, Never>)?
    /// Only the newest fetch may apply its answer, even when an older one asked for the same choices.
    @ObservationIgnored private var optionsGeneration = 0
    /// The choices the conversation was made from, while its first message is still to be accepted.
    @ObservationIgnored private var createdPicks: ConversationPicks?
    /// What that conversation runs with, whatever the defaults have become since.
    @ObservationIgnored private var createdUse: ConversationPicks?
    @ObservationIgnored private var foldersRequest = 0
    @ObservationIgnored private var requestedFolderFilter = ""
    @ObservationIgnored private var pendingFolderFilter: Task<Void, Never>?

    /// `picks` counts as changed in this pane, so it holds across projects. `rememberedChoices` is
    /// what was last used in a folder, read when the pane opens and each time its project changes.
    public init(
        session: ConversationSession,
        conversationID: String? = nil,
        baseFolder: String,
        serverName: String = "the server",
        picks: ConversationPicks = ConversationPicks(),
        usedFolders: [ConversationUsedFolder] = [],
        rememberedChoices: @escaping @MainActor (_ folder: String) -> ConversationPicks = { _ in ConversationPicks() },
        openURL: @escaping @MainActor (URL, _ fromAgent: Bool) -> Void,
        pickFolderElsewhere: @escaping @MainActor () async -> String?
    ) {
        self.session = session
        self.conversationID = conversationID
        self.baseFolder = baseFolder
        self.serverName = serverName
        self.rememberedChoices = rememberedChoices
        choices = ConversationChoiceLayers(
            changes: picks, remembered: rememberedChoices(picks.project ?? baseFolder))
        self.usedFolders = usedFolders
        openURLAction = openURL
        pickFolderElsewhereAction = pickFolderElsewhere
        canOpen = { url in
            #if os(iOS)
            !url.pointsAtThisMachine
            #else
            true
            #endif
        }
    }

    // MARK: Lifecycle

    /// Safe to call every time the view appears.
    public func activate() async {
        session.start()
        if let conversationID { session.open(conversationID) }
        guard await waitForConnection() else { return }
        // Asked again each time: the server's settings and setup script can have changed since.
        await loadOptions()
    }

    public func openExisting(_ summary: ConversationSummary) {
        if let onOpenExisting {
            onOpenExisting(summary)
            return
        }
        conversationID = summary.id
        actionError = nil
        pagesSeenThrough = nil
        firstSendWasRefused = false
        createdPicks = nil
        session.open(summary.id)
        Task { await ensureOptions() }
    }

    public func retryCatchUp() {
        guard let conversationID else { return }
        session.open(conversationID)
    }

    // MARK: What is shown

    public var timeline: ConversationTimeline? {
        conversationID.map { session.timeline(for: $0) }
    }

    public var entries: [ConversationEntry] { timeline?.entries ?? [] }
    public var summary: ConversationSummary? { timeline?.summary }
    public var state: ConversationState { timeline?.state ?? .idle }
    public var status: ConversationStatus? { timeline?.status }
    public var isWorking: Bool { state.kind == .working }

    /// A turn is in flight, whether it is running or stopped on the person.
    public var canInterrupt: Bool { state.isInTurn }

    /// Only work the agent left running is still going.
    public var canStopBackground: Bool {
        state.worksInBackground && session.supports(ConversationFeature.stopBackground)
    }

    /// A message can go into the turn that is running rather than wait for it to end.
    public var canSteer: Bool {
        canInterrupt && !choicesAreOpen && session.supports(ConversationFeature.steer)
    }

    /// Messages the agent has yet to take up, which are shown at the composer and not in the
    /// conversation.
    public var messageQueue: [ConversationMessageEntry] { timeline?.waitingMessages ?? [] }

    /// The conversation, without what `messageQueue` shows.
    public var transcript: [ConversationEntry] { timeline?.settledEntries ?? [] }

    func time(of entry: ConversationEntry) -> Date? { timeline?.time(of: entry) }

    private var queuedMessages: [String] {
        messageQueue.filter { $0.delivery == .queued }.map(\.id)
    }

    /// Whether `message` is the one to steer from: the last queued, which takes the whole queue
    /// with it so that nothing arrives out of order.
    public func offersSteer(from message: ConversationMessageEntry) -> Bool {
        canSteer && message.delivery == .queued && queuedMessages.last == message.id
    }

    /// Names are shown only for what other devices did.
    func isOwn(_ author: ConversationAuthor) -> Bool { session.isThisDevice(author) }

    private var hasLoggedMessage: Bool {
        entries.contains {
            if case .userMessage(let message) = $0 { message.author != nil && !message.isFromMyTerm } else { false }
        }
    }

    /// Agent, profile and project can still change: nothing has been accepted by an agent yet.
    public var choicesAreOpen: Bool {
        conversationID == nil || (firstSendWasRefused && !hasLoggedMessage)
    }
    public var isLive: Bool { conversationID.map { session.liveConversations.contains($0) } ?? false }
    public var catchUpProblem: String? { conversationID.flatMap { session.subscriptionProblems[$0] } }

    public var title: String {
        summary?.title ?? (conversationID == nil ? "New conversation" : "Conversation")
    }

    public var agent: ConversationAgent {
        if choicesAreOpen { return picks.agent ?? summary?.agent ?? matchingOptions?.defaults.agent ?? .claude }
        return summary?.agent ?? .claude
    }

    public var agentName: String { ConversationWording.agentName(agent) }

    private var agentInfo: ConversationAgentInfo? {
        if let info = options?.agents.first(where: { $0.agent == agent }) { return info }
        if case .ready(let agents) = session.connection { return agents.first { $0.agent == agent } }
        return nil
    }

    /// The agent this pane would use, when the server says it cannot run it.
    public var unavailableAgent: ConversationAgentInfo? {
        agentInfo.flatMap { $0.available ? nil : $0 }
    }

    public var needsServerUpdate: Bool {
        if serverNeedsUpdate { return true }
        if case .failed(let message) = session.connection { return message.contains("protocol") }
        return false
    }

    public var isConnected: Bool {
        if case .ready = session.connection { true } else { false }
    }

    /// Why nothing can be sent right now; nil when the composer is usable.
    public var composerDisabledReason: String? {
        if needsServerUpdate { return "Update the MyTerm server on \(serverName) first" }
        switch session.connection {
        case .connecting: return "Connecting to \(serverName)…"
        case .disconnected: return "Can't send while reconnecting"
        case .failed(let message): return message
        case .ready: break
        }
        if summary?.archived == true { return "This conversation is archived" }
        if unavailableAgent != nil { return "\(agentName) isn't ready on \(serverName)" }
        if isCreating { return "Starting the conversation…" }
        return nil
    }

    public var canSend: Bool {
        // One at a time: a second send's outcome must not be mistaken for the first's.
        composerDisabledReason == nil && !isSending && !isPreparingImages && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // Sending before the choices arrive would create with another agent's or folder's defaults.
            && (!choicesAreOpen || loadedOptionsKey == optionsKey)
    }

    /// The folder the conversation was started in: the project picked for it, else the workspace's.
    public var originFolder: String? { summary.map { $0.startFolder ?? $0.baseFolder } }

    /// Where the agent is working now.
    public var workingFolder: String? { status?.folder ?? summary?.folder }

    public var artifacts: [ConversationArtifactGroup] {
        guard let artifacts = timeline?.artifacts else { return [] }
        return [
            ConversationArtifactGroup(title: "Pull requests", artifacts: artifacts.pullRequests),
            ConversationArtifactGroup(title: "Issues", artifacts: artifacts.issues),
            ConversationArtifactGroup(title: "Files", artifacts: artifacts.files),
            ConversationArtifactGroup(title: "Links", artifacts: artifacts.links),
            ConversationArtifactGroup(title: "Opened by the agent", artifacts: artifacts.opened),
            ConversationArtifactGroup(title: "Other", artifacts: artifacts.other),
        ].filter { !$0.artifacts.isEmpty }
    }

    public var artifactCount: Int { timeline?.artifacts.all.count ?? 0 }

    /// The groups with what the search finds. Every typed word has to be in a row's title, address,
    /// file name or kind.
    public var filteredArtifacts: [ConversationArtifactGroup] {
        let words = Self.folded(artifactSearch).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return artifacts }
        return artifacts.compactMap { group in
            let found = group.artifacts.filter { artifact in
                let text = Self.folded([
                    artifact.title, artifact.url, artifact.path, artifact.name, artifact.kind.value, group.title,
                ].compactMap { $0 }.joined(separator: " "))
                return words.allSatisfy { text.contains($0) }
            }
            return found.isEmpty ? nil : ConversationArtifactGroup(title: group.title, artifacts: found)
        }
    }

    public var isSearchingArtifacts: Bool { !artifactSearch.allSatisfy(\.isWhitespace) }

    public var artifactCountText: String {
        guard isSearchingArtifacts else { return "\(artifactCount)" }
        return "\(filteredArtifacts.reduce(0) { $0 + $1.artifacts.count }) of \(artifactCount)"
    }

    private static func folded(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// For Find. False when there is no panel to search, so the command can mean something else.
    @discardableResult
    public func focusArtifactSearch() -> Bool {
        guard isShowingArtifacts else { return false }
        artifactSearchFocusRequest += 1
        return true
    }

    /// Escape in the panel: the search goes first, then the panel.
    @discardableResult
    public func escapeArtifacts() -> Bool {
        if !artifactSearch.isEmpty {
            artifactSearch = ""
        } else if isShowingArtifacts {
            isShowingArtifacts = false
        } else {
            return false
        }
        return true
    }

    // MARK: Widths

    /// nil is the whole pane.
    var readingColumn: CGFloat? { usesReadingWidth ? ConversationMetrics.column : nil }

    var columnWidth: CGFloat { readingColumn ?? .infinity }

    /// How wide a message of the person's can be in a column this wide.
    func bubbleWidth(pane: CGFloat) -> CGFloat {
        max(0, (min(pane, columnWidth) * ConversationMetrics.bubbleShare).rounded())
    }

    /// At most 60% of the pane and never so wide that the conversation gets less than its minimum,
    /// which wins over the panel's own minimum in a pane too narrow for both.
    func artifactsPanelWidth(pane: CGFloat) -> CGFloat { Self.fitted(CGFloat(artifactsWidth), pane: pane) }

    /// Takes what the handle was dragged to, kept within what the pane allows.
    func resizeArtifacts(to width: CGFloat, pane: CGFloat) {
        artifactsWidth = Double(Self.fitted(width, pane: pane))
    }

    private static func fitted(_ width: CGFloat, pane: CGFloat) -> CGFloat {
        let widest = max(0, min(pane * 0.6, pane - ConversationMetrics.narrowestColumn - 1)).rounded(.down)
        return min(max(width.rounded(), ConversationMetrics.narrowestSidePanel), widest)
    }

    /// The permission or question the given turn is stopped on.
    public func openPrompt(inTurn turn: String) -> ConversationPrompt? {
        for case .prompt(let entry) in entries where entry.isOpen && entry.request.turn == turn {
            return entry.request
        }
        return nil
    }

    /// The state line in two parts: the label, which is never cut, and the detail, which is.
    var stateLineParts: (title: String?, detail: String?)? {
        switch stateLine {
        case .connection(let text): (nil, text)
        case .state(let state):
            // What it is, rather than how much: the count is beside it.
            (ConversationWording.stateTitle(state), state.worksInBackground
                ? state.background.map(ConversationWording.backgroundTitle).joined(separator: ", ")
                : ConversationWording.stateDetail(state))
        case nil: nil
        }
    }

    var stateLineText: String? {
        stateLineParts.map { [$0.title, $0.detail].compactMap { $0 }.joined(separator: " · ") }
    }

    /// What has to change for an opened state line to fold again.
    var stateLineKind: String? {
        switch stateLine {
        case .connection: "connection"
        case .state(let state): "\(ConversationWording.shownKind(state))"
        case nil: nil
        }
    }

    var isStateLineExpanded: Bool { expandedStateKind != nil && expandedStateKind == stateLineKind }

    /// Only a line that is cut, or has been opened out, does anything when clicked.
    var canToggleStateLine: Bool {
        isStateLineExpanded || (stateLineText != nil && truncatedStateText == stateLineText)
    }

    func stateLineMeasured(_ text: String, isTruncated: Bool) {
        if isTruncated {
            truncatedStateText = text
        } else if truncatedStateText == text {
            truncatedStateText = nil
        }
    }

    func toggleStateLine() {
        guard canToggleStateLine else { return }
        expandedStateKind = isStateLineExpanded ? nil : stateLineKind
    }

    public var stateLine: ConversationStateLine? {
        guard conversationID != nil, !needsServerUpdate else { return nil }
        if !isConnected {
            let connection = switch session.connection {
            case .connecting: "Connecting to \(serverName)…"
            case .failed(let message): message
            case .disconnected, .ready: "Reconnecting to \(serverName)…"
            }
            return .connection(isWorking || state.worksInBackground ? "\(connection) · \(agentName) keeps working" : connection)
        }
        if ConversationWording.shownKind(state) != .idle { return .state(state) }
        // Idle is only news once something has run.
        let hasRun = entries.contains {
            switch $0 {
            case .work, .answer: true
            default: false
            }
        }
        return hasRun ? .state(.idle) : nil
    }

    /// Call as the state changes, so the elapsed time starts and stops with the turn.
    public func noteWorking() {
        if !isWorking {
            workingSince = nil
        } else if workingSince == nil {
            workingSince = Date()
        }
    }

    // MARK: Opening links

    /// Links come from agent output, so only web and file addresses are ever handed to the host app.
    nonisolated static func isOpenable(_ url: URL) -> Bool {
        ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "")
    }

    public func open(_ address: String, fromAgent: Bool) {
        guard let url = URL(string: address) else {
            actionError = "That address cannot be opened."
            return
        }
        open(url, fromAgent: fromAgent)
    }

    public func open(_ url: URL, fromAgent: Bool) {
        guard Self.isOpenable(url) || handlesAnyLink && !fromAgent else {
            actionError = "Only web and file links can be opened from a conversation."
            return
        }
        // Only the path is handed on, so a file named on another machine would open this one's.
        if url.isFileURL, !["", "localhost"].contains(url.host()?.lowercased() ?? "") {
            actionError = "That link is to a file on another machine, which can't be opened from here."
            return
        }
        // A file the person asked for is the host's to show; a page the agent opened is not.
        if url.isFileURL, !fromAgent, let openFile {
            openFile(url.path(percentEncoded: false))
            return
        }
        openURLAction(url, fromAgent)
    }

    public var openRequestIDs: [String] {
        entries.compactMap { if case .openedPage(let request) = $0 { request.open } else { nil } }
    }

    /// Opens pages the agent asked for since this pane caught up. Pages already in the history
    /// when an existing conversation is first shown are left for the person to open.
    public func syncAgentPages() {
        guard isLive else { return }
        let requests: [ConversationOpenRequest] = entries.compactMap {
            if case .openedPage(let request) = $0 { request } else { nil }
        }
        // By place in the log, as older pages come in when the person scrolls up.
        defer { pagesSeenThrough = timeline?.lastSequence }
        guard autoOpensAgentPages, let pagesSeenThrough, let sequences = timeline?.openSequences else { return }
        for request in requests where (sequences[request.open] ?? 0) > pagesSeenThrough {
            if let url = URL(string: request.url), canOpen(url) { open(url, fromAgent: true) }
        }
    }

    // MARK: Work groups and rows

    public func toggleGroup(_ id: String) {
        if openGroups.remove(id) == nil { openGroups.insert(id) }
    }

    public func detail(for item: String) -> ConversationItemDetail? { timeline?.details[item] }

    public func toggleItem(_ item: String) async {
        if openItems.remove(item) != nil { return }
        openItems.insert(item)
        switch detail(for: item) {
        case nil, .failed: await loadDetail(item)
        case .loading, .loaded: if isStale(item) { await loadDetail(item) }
        }
    }

    /// The item completed after its detail was fetched, so the output may be missing from it.
    private func isStale(_ item: String) -> Bool { timeline?.staleDetails.contains(item) ?? false }

    /// Open rows whose detail has to be asked for again; closed ones wait to be opened.
    /// Closes the details of what the transcript let go of, which went with it.
    func closeDetailsLetGo() {
        guard let held = timeline?.heldItems else { return }
        openItems.formIntersection(held)
        expandedDetails.formIntersection(held)
    }

    public var staleOpenItems: Set<String> { openItems.intersection(timeline?.staleDetails ?? []) }

    public func refetchStaleDetails() async {
        for item in staleOpenItems.sorted() { await loadDetail(item) }
    }

    public func setRaw(_ raw: Bool, item: String) async {
        if raw { rawItems.insert(item) } else { rawItems.remove(item) }
        if case .loaded(_, let loadedRaw) = detail(for: item), loadedRaw == raw, !isStale(item) { return }
        await loadDetail(item)
    }

    public func loadDetail(_ item: String) async {
        guard let conversationID else { return }
        await session.loadDetail(item, in: conversationID, raw: rawItems.contains(item))
    }

    public func showAllDetail(_ item: String) {
        expandedDetails.insert(item)
    }

    // MARK: Scrolling

    /// Following stops only when the person scrolls up: content growing under a still offset,
    /// as a streamed answer does, keeps the view pinned. So does a change of height, after which
    /// the scroll view goes to the bottom and then back to the offset it had.
    public func scrollChanged(offset: CGFloat, contentHeight: CGFloat, viewportHeight: CGFloat) {
        defer {
            lastScrollOffset = offset
            lastContentHeight = contentHeight
            lastViewportHeight = viewportHeight
        }
        if lastViewportHeight > 0, abs(viewportHeight - lastViewportHeight) >= 1 { offsetBeforeResize = lastScrollOffset }
        if contentHeight - offset - viewportHeight <= 24 {
            isPinnedToBottom = true
        } else if offset < lastScrollOffset - 1, abs(contentHeight - lastContentHeight) < 1 {
            if let before = offsetBeforeResize, abs(offset - before) < 1 {
                offsetBeforeResize = nil
            } else {
                isPinnedToBottom = false
            }
        }
    }

    public func toggleNote(_ id: String) {
        if openNotes.remove(id) == nil { openNotes.insert(id) }
    }

    public func jumpToLatest() {
        isPinnedToBottom = true
    }

    // MARK: Earlier parts

    /// Whether the conversation goes further back than what is loaded.
    public var hasEarlier: Bool { timeline?.hasEarlier ?? false }
    public var isLoadingEarlier: Bool { conversationID.map { session.loadingEarlier.contains($0) } ?? false }
    public var earlierProblem: String? { conversationID.flatMap { session.earlierProblems[$0] } }

    public func loadEarlier() {
        guard let conversationID, hasEarlier, !isLoadingEarlier else { return }
        Task { await session.loadEarlier(conversationID) }
    }

    /// What is further up stays loaded while the person is there.
    func reportReading() {
        guard let conversationID else { return }
        session.setReading(!isPinnedToBottom && !isShutDown && !isHidden, earlierPartOf: conversationID, reader: readerID)
    }

    // MARK: Sending

    /// `steer` puts the message into the running turn; with none running it is an ordinary send.
    public func send(steer: Bool = false) async {
        guard canSend, !isShutDown else { return }
        let text = draft
        let images = sendableImages
        let files = sendableFiles
        // Bringing a message back can add its images to a draft that has its own.
        guard images.count + files.count <= Self.imageLimit else {
            actionError = Self.tooManyImages
            return
        }
        let isFirst = choicesAreOpen
        if isFirst, let problem = Self.sizeProblem(ConversationFileLines.compose(text, files: (sendsImagesAsText ? images : []) + files),
                                                    images: sendsImagesAsText ? [] : images) {
            actionError = problem
            return
        }
        isSending = true
        isShowingSettings = false
        draft = ""
        attachedImages = []
        actionError = nil
        isPinnedToBottom = true
        // Where this message is going is settled now: waiting for the skill list takes a while,
        // and what is translated for one agent and folder must not be created in another.
        let target = conversationID
        let creation = target == nil || isFirst && createdPicks != picks ? creationRequest() : nil
        let chosen = picks
        let used = creation == nil ? createdUse ?? usedChoices : usedChoices
        // A refusal gives back what was typed, not this.
        guard let translation = await translated(text), conversationID == target, !isShutDown else {
            isSending = false
            restoreDraft(text, images: images + files)
            return
        }
        let imagesAsText = sendsImagesAsText
        let outgoing = ConversationFileLines.compose(translation, files: (imagesAsText ? images : []) + files)
        let outgoingImages = imagesAsText ? [] : images
        var replaced: String?
        let conversation: String
        if let target, creation == nil {
            conversation = target
        } else {
            replaced = target
            guard let creation, let created = await create(creation, from: chosen) else {
                isSending = false
                restoreDraft(text, images: images + files)
                return
            }
            // Closed meanwhile: no tab shows the conversation, so nothing may start in it.
            guard !isShutDown else {
                isSending = false
                restoreDraft(text, images: images + files)
                await end(created)
                return
            }
            conversation = created
            createdUse = used
        }
        let request = UUID().uuidString
        var wasRefused = false
        do {
            try await session.send(outgoing, images: outgoingImages, to: conversation, steer: steer, id: request)
            firstSendWasRefused = false
            createdPicks = nil
        } catch {
            actionError = error.localizedDescription
            // The session decides what a failure says about delivery. A message that may have been
            // stored must not go back in the composer or reopen the choices.
            // Only this request's own message counts; it is gone when the log already holds it.
            wasRefused = unlogged(in: conversation).contains { $0.request == request && $0.delivery == .undelivered }
            if isFirst { firstSendWasRefused = wasRefused }
            // Otherwise the message stays in the transcript with its delivery state.
            // A model on its way out keeps a certainly undelivered message: its transcript goes with it.
            if (isFirst || isShutDown) && wasRefused || error as? ConversationSessionError == .messageTooLarge {
                restoreDraft(text, images: images + files)
            }
        }
        // The tab went before it could name the conversation, so closing it had nothing to end.
        if isFirst, isTabClosed { await end(conversation) }
        // An uncertain send counts: the conversation exists, and these are the choices last used.
        if isFirst, !wasRefused { onChoicesUsed?(used.project ?? baseFolder, used) }
        // Settled; what is left is housekeeping that must not hold up the next message.
        isSending = false
        // Left unarchived: another client may have used it, and archiving would stop that work.
        if let replaced, replaced != conversation { await session.close(replaced) }
        // The conversation's own agent and folder are what the choices are for from here on.
        if isFirst { await ensureOptions() }
    }

    /// Messages of this client that the server's log does not hold.
    private func unlogged(in conversation: String) -> [ConversationMessageEntry] {
        session.timeline(for: conversation).entries.compactMap {
            if case .userMessage(let message) = $0, message.author == nil { message } else { nil }
        }
    }

    /// Checked before creating, so a message that can never be sent leaves no conversation behind.
    private static func sizeProblem(_ text: String, images: [ConversationImage]) -> String? {
        do {
            _ = try ConversationFrameCodec.frame(
                ConversationRequest.Send(conversation: UUID().uuidString, text: text, images: images), id: UUID().uuidString)
            return nil
        } catch {
            return ConversationSessionError.messageTooLarge.localizedDescription
        }
    }

    private func restoreDraft(_ text: String, images: [ConversationImage]) {
        let text = reattach(images, to: text)
        caret = nil
        draft = draft.isEmpty ? text : "\(text)\n\(draft)"
    }

    /// Puts an unsent message back in the composer; sending it again is the person's call.
    public func reuse(_ message: ConversationMessageEntry) {
        let parts = ConversationFileLines.split(message.text)
        restoreDraft(parts.text, images: message.images + parts.files)
    }

    private func creationRequest() -> ConversationRequest.Create {
        let starting = startingChoices
        return ConversationRequest.Create(
            agent: agent,
            baseFolder: baseFolder,
            folder: picks.project ?? baseFolder,
            model: starting.model,
            reasoning: starting.reasoning,
            permissions: starting.permissions,
            profile: starting.profile,
            worktree: usesWorktree)
    }

    private func create(_ request: ConversationRequest.Create, from chosen: ConversationPicks) async -> String? {
        isCreating = true
        defer { isCreating = false }
        do {
            let summary = try await session.create(request, id: createRequestID)
            let replaced = conversationID == summary.id ? nil : conversationID
            conversationID = summary.id
            createdPicks = chosen
            firstSendWasRefused = false
            // Everything this conversation opens is new to this pane.
            pagesSeenThrough = 0
            session.open(summary.id)
            onConversationCreated?(summary, replaced)
            return summary.id
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    public func interrupt() async {
        guard let conversationID, canInterrupt else { return }
        await perform { try await self.session.interrupt(conversationID) }
    }

    public func stopBackground() async {
        guard let conversationID, canStopBackground else { return }
        await perform { try await self.session.stopBackground(conversationID) }
    }

    /// Steers the whole queue.
    public func steerQueue() async {
        guard let conversationID, canSteer, let last = queuedMessages.last else { return }
        await perform { try await self.session.steer(through: last, in: conversationID) }
    }

    private func end(_ conversation: String) async {
        await perform { try await self.session.end(conversation) }
        await session.close(conversation)
    }

    private func perform(_ action: () async throws -> Void) async {
        actionError = nil
        do { try await action() } catch { actionError = error.localizedDescription }
    }

    public func dismissError() {
        actionError = nil
    }

    // MARK: Prompts

    public func select(_ option: String, in prompt: ConversationPrompt) {
        guard !submittingPrompts.contains(prompt.prompt) else { return }
        promptText[prompt.prompt] = nil
        var selection = selectedOptions[prompt.prompt] ?? []
        if prompt.multi == true {
            if selection.remove(option) == nil { selection.insert(option) }
        } else {
            selection = [option]
        }
        selectedOptions[prompt.prompt] = selection
        lastChosenOptions[prompt.prompt] = option
    }

    public func canAnswer(_ prompt: ConversationPrompt) -> Bool {
        isLive && !answeringPrompts.contains(prompt.prompt) && !submittingPrompts.contains(prompt.prompt)
            && hasAnswer(prompt)
    }

    func setQuestionText(_ text: String, in prompt: ConversationPrompt) {
        guard !answeringPrompts.contains(prompt.prompt), !submittingPrompts.contains(prompt.prompt) else { return }
        promptText[prompt.prompt] = text
        if !trimmedText(prompt).isEmpty {
            selectedOptions[prompt.prompt] = nil
            lastChosenOptions[prompt.prompt] = nil
        }
    }

    func trimmedText(_ prompt: ConversationPrompt) -> String {
        (promptText[prompt.prompt] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func answer(_ prompt: ConversationPrompt) async {
        guard canAnswer(prompt), !hasNoteProblem(prompt) else { return }
        await answer(prompt, decision: questionDecision(prompt))
    }

    /// The answer as it stands on the card.
    func questionDecision(_ prompt: ConversationPrompt) -> ConversationDecision {
        let text = trimmedText(prompt)
        if !text.isEmpty { return .question(choices: [], text: text) }
        let selection = selectedOptions[prompt.prompt] ?? []
        let choices = prompt.options.map(\.id).filter(selection.contains)
        let written = (canSendNotes ? promptNotes[prompt.prompt] ?? [:] : [:])
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { choices.contains($0.key) && !$0.value.isEmpty }
        return .question(choices: choices, text: nil, notes: written.isEmpty ? nil : written)
    }

    public func answer(_ prompt: ConversationPrompt, decision: ConversationDecision) async {
        guard let conversationID, !answeringPrompts.contains(prompt.prompt) else { return }
        answeringPrompts.insert(prompt.prompt)
        promptErrors[prompt.prompt] = nil
        defer { answeringPrompts.remove(prompt.prompt) }
        do {
            try await session.answer(prompt.prompt, in: conversationID, decision: decision)
        } catch ConversationSessionError.server(.resolved, _) {
            // Someone else answered first; their answer is on its way in the log.
        } catch {
            promptErrors[prompt.prompt] = error.localizedDescription
        }
    }

    // MARK: Choices

    public var chips: [ConversationChip] {
        var chips: [ConversationChip] = []
        let options = matchingOptions
        let isOpen = choicesAreOpen
        let profileID = currentProfile
        let profiles = options?.profiles ?? []
        let profileLabel = self.profileLabel
        if isOpen {
            let agents = self.options?.agents ?? []
            chips.append(ConversationChip(
                kind: .agent, value: agentName, caption: "Agent",
                choices: agents.map {
                    ConversationChoice(id: $0.agent.value, label: ConversationWording.agentName($0.agent))
                },
                selected: agent.value))
            if !profiles.isEmpty {
                chips.append(ConversationChip(kind: .profile, value: profileLabel ?? "default", caption: "Profile",
                                              choices: profiles, selected: profileID))
            }
        } else {
            chips.append(ConversationChip(
                kind: .identity,
                value: [agentName, profileLabel].compactMap { $0 }.joined(separator: " · "),
                choices: []))
        }

        let models = options?.models ?? []
        let model = currentModel
        if model != nil || !models.isEmpty {
            chips.append(ConversationChip(
                kind: .model, value: model.map { modelLabel($0) } ?? "default model",
                choices: models, selected: model))
        }
        let reasonings = options?.reasonings ?? []
        let reasoning = currentReasoning
        if reasoning != nil || !reasonings.isEmpty {
            chips.append(ConversationChip(
                kind: .reasoning, value: reasoning ?? "default reasoning",
                choices: reasonings.map { ConversationChoice(id: $0, label: $0) }, selected: reasoning))
        }
        let permissions = currentPermissions
        chips.append(ConversationChip(
            kind: .permissions, value: ConversationWording.permissionsName(permissions), caption: "Permissions",
            choices: offeredPermissions.map {
                ConversationChoice(id: $0.value, label: ConversationWording.permissionsName($0))
            },
            selected: permissions.value, agent: agent))
        return chips
    }

    var currentProfile: String? {
        choicesAreOpen ? startingChoices.profile : summary?.profile
    }

    var profileLabel: String? {
        let profiles = matchingOptions?.profiles ?? []
        return currentProfile.map { id in profiles.first { $0.id == id }?.label ?? id }
    }

    /// The levels the server offers for these choices, the one with no sandbox last.
    var offeredPermissions: [ConversationPermissions] {
        let offered = matchingOptions?.offeredPermissions ?? [.ask, .plan, .skip]
        return offered.filter { $0 != .full } + offered.filter { $0 == .full }
    }

    /// What a conversation created now would start with.
    private var startingChoices: ConversationStartingChoices {
        let options = matchingOptions
        let offered = ConversationStartingChoices(
            profile: options?.defaults.profile, model: options?.defaults.model,
            reasoning: options?.defaults.reasoning, permissions: options?.defaults.permissions,
            worktree: options?.defaults.worktree)
        // With a script the server's defaults are its answer; without one they are the agent's own.
        let scripted = usesSetupScript()
        var choices = ConversationStartingChoices.resolve(
            agentDefault: scripted ? ConversationStartingChoices() : offered,
            settings: settingsDefaults(agent).limited(
                toModels: options?.models.map(\.id) ?? [], reasonings: options?.reasonings ?? [],
                profiles: options?.profiles.map(\.id) ?? []),
            script: scripted ? offered : nil,
            picked: ConversationStartingChoices(
                profile: picks.profile, model: picks.model, reasoning: picks.reasoning,
                permissions: picks.permissions, worktree: picks.worktree))
        // A stored or picked "full" the server no longer offers becomes the nearest level it does.
        if choices.permissions == .full, !offeredPermissions.contains(.full) { choices.permissions = .skip }
        return choices
    }

    /// What a conversation started now runs with, for a host to remember: a choice that was left as
    /// it stood was used as much as one that was changed.
    private var usedChoices: ConversationPicks {
        let starting = startingChoices
        var used = picks
        used.agent = agent
        used.profile = starting.profile
        used.model = starting.model
        used.reasoning = starting.reasoning
        if offersWorktree { used.worktree = usesWorktree }
        // Permissions are only remembered where they were picked, so tightening the setting reaches
        // every other project, and as they were granted, not as asked for.
        if used.permissions != nil { used.permissions = starting.permissions }
        return used
    }

    public var currentModel: String? {
        if choicesAreOpen { return startingChoices.model }
        return status?.model ?? summary?.model
    }

    public var currentReasoning: String? {
        if choicesAreOpen { return startingChoices.reasoning }
        return status?.reasoning ?? summary?.reasoning
    }

    public var currentPermissions: ConversationPermissions {
        if choicesAreOpen { return startingChoices.permissions ?? .ask }
        return status?.permissions ?? summary?.permissions ?? .ask
    }

    public func choose(_ kind: ConversationChip.Kind, _ value: String) async {
        guard let conversationID, !choicesAreOpen else {
            switch kind {
            case .agent:
                let agent = ConversationAgent(value)
                guard !isCreating, agent != self.agent else { return }
                updatePicks { $0.choose(agent) }
                await loadOptions()
            case .profile: updatePicks { $0.changes.profile = value }
            case .model: updatePicks { $0.changes.model = value }
            case .reasoning: updatePicks { $0.changes.reasoning = value }
            case .permissions: updatePicks { $0.changes.permissions = ConversationPermissions(value) }
            case .identity: break
            }
            return
        }
        await perform {
            switch kind {
            case .model: try await self.session.setModel(value, in: conversationID)
            case .reasoning: try await self.session.setReasoning(value, in: conversationID)
            case .permissions:
                try await self.session.setPermissions(ConversationPermissions(value), in: conversationID)
            case .identity, .agent, .profile: break
            }
        }
    }

    private func updatePicks(_ change: (inout ConversationChoiceLayers) -> Void) {
        // The conversation being created is made from the choices as they were when it was asked for.
        guard !isCreating, heldMessage == nil else { return }
        change(&choices)
        // A repeated create with the old id would return the conversation made from the old choices.
        createRequestID = UUID().uuidString
        onPicksChanged?(picks)
    }

    struct OptionsKey: Equatable {
        var agent: ConversationAgent?
        var project: String?
    }

    var optionsKey: OptionsKey {
        choicesAreOpen
            ? OptionsKey(agent: picks.agent, project: picks.project)
            : OptionsKey(agent: summary?.agent, project: summary?.folder)
    }

    /// `options` as far as it applies to what is chosen now. The server may answer with another
    /// agent's catalogs, which must not be offered or defaulted to for this one.
    var matchingOptions: ConversationOptionsResult? {
        let key = optionsKey
        guard var result = options, loadedOptionsKey == key else { return nil }
        if let agent = key.agent, result.defaults.agent != agent {
            result.models = []
            result.reasonings = []
            result.profiles = []
            result.defaults = .init(agent: agent, permissions: result.defaults.permissions,
                                    worktree: result.defaults.worktree)
        }
        return result
    }

    /// For the host, after it changes something the server offers. A fetch already running may
    /// have been answered from before the change, so it is replaced.
    public func refreshOptions() async {
        runningOptions = nil
        optionsGeneration += 1
        await loadOptions()
    }

    /// Fetches the choices again; a fetch already running for the same choices is shared.
    public func loadOptions() async {
        guard isConnected else { return }
        let key = optionsKey
        if let running = runningOptions, running.key == key {
            await running.task.value
            return
        }
        runningOptions?.task.cancel()
        optionsGeneration += 1
        let generation = optionsGeneration
        let task = Task { await fetchOptions(key, generation: generation) }
        runningOptions = (key, task)
        await task.value
        if generation == optionsGeneration { runningOptions = nil }
    }

    func ensureOptions() async {
        if options == nil || loadedOptionsKey != optionsKey { await loadOptions() }
    }

    private func fetchOptions(_ key: OptionsKey, generation: Int) async {
        do {
            // The setup script starts from the settings of the agent being asked about. A started
            // conversation has nothing left to start.
            let asked = choicesAreOpen ? startingSettings(for: key.agent ?? agent) : nil
            var result = try await session.options(agent: key.agent, baseFolder: baseFolder, project: key.project,
                                                   starting: asked)
            // With no agent asked for, the server chooses one, and its settings may differ.
            if choicesAreOpen, key.agent == nil, generation == optionsGeneration {
                let answered = startingSettings(for: result.defaults.agent)
                if answered != asked {
                    result = try await session.options(agent: nil, baseFolder: baseFolder, project: key.project,
                                                       starting: answered)
                }
            }
            guard generation == optionsGeneration, key == optionsKey else { return }
            // Asking again about the same choices never takes a pick back.
            let choicesChanged = loadedOptionsKey != key
            options = result
            optionsError = nil
            loadedOptionsKey = key
            if choicesChanged { dropPicksNotOffered(by: result, for: key) }
            // Dropping a model can give the agent back to the folder, whose choices are others.
            if key != optionsKey { await loadOptions() }
        } catch {
            guard generation == optionsGeneration, key == optionsKey else { return }
            // A failed refresh leaves what was already loaded for these choices on screen.
            guard loadedOptionsKey != key else { return }
            options = nil
            optionsError = error.localizedDescription
            // Nothing is sent without the server's defaults for these choices.
            loadedOptionsKey = nil
        }
    }

    private func startingSettings(for agent: ConversationAgent) -> ConversationStartingChoices? {
        let settings = settingsDefaults(agent)
        return settings == ConversationStartingChoices() ? nil : settings
    }

    private func dropPicksNotOffered(by result: ConversationOptionsResult, for key: OptionsKey) {
        guard choicesAreOpen else { return }
        var kept = choices
        kept.dropNotOffered(by: result, asked: key.agent)
        if kept != choices { updatePicks { $0 = kept } }
    }

    /// Waits without polling; false when the connection has failed or the task was cancelled.
    private func waitForConnection() async -> Bool {
        while !isConnected {
            if case .failed = session.connection { return false }
            let (changes, continuation) = AsyncStream.makeStream(of: Void.self)
            withObservationTracking {
                _ = session.connection
            } onChange: {
                continuation.finish()
            }
            for await _ in changes {}
            if Task.isCancelled { return false }
        }
        return true
    }

    // MARK: Project

    /// Only a setup script can make a worktree. A host that does not know the server has one still
    /// learns it from a script that gives a default.
    public var offersWorktree: Bool { usesSetupScript() || matchingOptions?.defaults.worktree != nil }

    public var usesWorktree: Bool { offersWorktree && (startingChoices.worktree ?? false) }

    public func setWorktree(_ worktree: Bool) {
        updatePicks { $0.changes.worktree = worktree }
    }

    /// The server's conversations that were started where the composer now points.
    public var openableConversations: [ConversationSummary] {
        let folder = picks.project ?? baseFolder
        return session.conversations.filter { !$0.archived && $0.belongs(toFolder: folder) }
    }

    public var projectName: String {
        picks.project.map(ConversationWording.folderName) ?? ConversationWording.folderName(baseFolder)
    }

    public func showProjectPicker() async {
        browsedFolder = picks.project ?? baseFolder
        folders = nil
        foldersError = nil
        folderFilter = ""
        requestedFolderFilter = ""
        highlightedRow = 0
        isShowingProjectPicker = true
        await browse(to: browsedFolder)
    }

    /// Closing is choosing: the folder shown becomes the project. The choice is made before this
    /// returns; the task is the reload of what the new folder offers.
    @discardableResult
    public func closeProjectPicker() -> Task<Void, Never>? {
        guard isShowingProjectPicker else { return nil }
        isShowingProjectPicker = false
        pendingFolderFilter?.cancel()
        // A listing still on its way must not move the folder after it has been chosen.
        foldersRequest += 1
        let isWorkspace = Self.trimmedFolder(browsedFolder) == Self.trimmedFolder(baseFolder)
        guard setProject(isWorkspace ? nil : browsedFolder) else { return nil }
        return Task { await loadOptions() }
    }

    public var canBrowseUp: Bool { Self.trimmedFolder(browsedFolder) != "/" }

    public func browseUp() async {
        guard canBrowseUp else { return }
        await browse(to: (browsedFolder as NSString).deletingLastPathComponent)
    }

    /// Goes into `folder`, or stays put with the reason when it cannot be listed.
    private func browse(to folder: String) async {
        pendingFolderFilter?.cancel()
        foldersRequest += 1
        let request = foldersRequest
        do {
            let result = try await session.folders(in: folder, filter: nil)
            guard request == foldersRequest else { return }
            browsedFolder = folder
            folders = result
            foldersError = nil
            folderFilter = ""
            requestedFolderFilter = ""
            highlightedRow = 0
        } catch {
            guard request == foldersRequest else { return }
            foldersError = error.localizedDescription
        }
    }

    /// Searches once typing pauses: the server takes only a few requests at a time.
    public func folderFilterChanged() {
        highlightedRow = 0
        pendingFolderFilter?.cancel()
        guard folderFilter != requestedFolderFilter else { return }
        pendingFolderFilter = Task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await loadFolders()
        }
    }

    public func loadFolders() async {
        foldersRequest += 1
        let request = foldersRequest
        highlightedRow = 0
        requestedFolderFilter = folderFilter
        let folder = browsedFolder.isEmpty ? baseFolder : browsedFolder
        do {
            let result = try await session.folders(in: folder, filter: folderFilter.isEmpty ? nil : folderFilter)
            guard request == foldersRequest else { return }
            folders = result
            foldersError = nil
        } catch {
            guard request == foldersRequest else { return }
            foldersError = error.localizedDescription
        }
    }

    public var pickerRows: [ConversationPickerRow] {
        let current = Self.trimmedFolder(browsedFolder.isEmpty ? baseFolder : browsedFolder)
        let isWorkspace = current == Self.trimmedFolder(baseFolder)
        let prefix = current == "/" ? current : current + "/"
        // Narrowed here too, so Return cannot enter a folder the typed filter has already ruled out.
        let matching = (folders?.entries ?? []).filter {
            folderFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(folderFilter)
        }
        var rows = matching.map {
            ConversationPickerRow.folder(path: prefix + $0.name, name: $0.name,
                                         isRepository: $0.isRepository, branch: $0.branch)
        }
        if isWorkspace {
            let listed = Set((folders?.entries ?? []).map { prefix + $0.name })
            rows += usedFolders
                .filter { !listed.contains($0.path) }
                .filter { folderFilter.isEmpty || $0.name.localizedCaseInsensitiveContains(folderFilter) }
                .map(ConversationPickerRow.used)
        }
        return rows + (isWorkspace ? [.elsewhere] : [.elsewhere, .workspace])
    }

    /// What the list says when there is no folder in it to go into.
    public var pickerEmptyText: String? {
        guard let folders else { return nil }
        if folderFilter.isEmpty { return folders.entries.isEmpty ? "No folders inside" : nil }
        return enterableRowCount == 0 ? "No folders match" : nil
    }

    /// The folders lead the list. The rows after them take a click, never the arrows or Return.
    private var enterableRowCount: Int {
        pickerRows.prefix {
            switch $0 {
            case .folder, .used: true
            case .elsewhere, .workspace: false
            }
        }.count
    }

    public func moveHighlight(by step: Int) {
        let count = enterableRowCount
        guard count > 0 else { return }
        highlightedRow = ((highlightedRow + step) % count + count) % count
    }

    public func chooseHighlighted() async {
        guard highlightedRow < enterableRowCount else { return }
        await choose(pickerRows[highlightedRow])
    }

    public func choose(_ row: ConversationPickerRow) async {
        switch row {
        case .folder(let path, _, _, _): await browse(to: path)
        case .used(let folder): await browse(to: folder.path)
        case .workspace: await browse(to: baseFolder)
        case .elsewhere:
            let reload = closeProjectPicker()
            if let path = await pickFolderElsewhereAction(), setProject(path) {
                await loadOptions()
            } else {
                await reload?.value
            }
        }
    }

    private static func trimmedFolder(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// Whether the project changed.
    private func setProject(_ project: String?) -> Bool {
        let before = picks.project
        guard project != before else { return false }
        let remembered = rememberedChoices(project ?? baseFolder)
        updatePicks { $0.move(to: project, remembered: remembered) }
        guard picks.project != before else { return false }
        // Back on a project before the last one answered, its old answer would pass for the new one.
        loadedOptionsKey = nil
        onProjectChanged?(project)
        return true
    }
}
