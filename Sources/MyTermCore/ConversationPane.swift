import Foundation

/// What a new workspace or a new pane starts with.
public enum NewPaneContent: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case terminal
    case browser
    case conversation

    /// One entry in a picker of these. Every kind is always listed, so the choice never
    /// disappears; one that cannot be picked yet is shown disabled.
    public struct Option: Equatable, Identifiable, Sendable {
        public let content: NewPaneContent
        public let isEnabled: Bool

        public var id: NewPaneContent { content }
    }

    public static func options(offersConversation: Bool) -> [Option] {
        allCases.map { Option(content: $0, isEnabled: $0 != .conversation || offersConversation) }
    }
}

/// A pane showing a conversation session. The transcript lives on the MyTerm server; the pane
/// only remembers which conversation it shows and enough to label itself before the server answers.
public struct ConversationPaneSession: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let paneID: PaneID
    /// nil until the first message creates the conversation on the server.
    public var conversationID: String?
    public var agent: ConversationAgent
    public var baseFolder: String
    public var folder: String
    public var title: String?

    public var id: PaneID { paneID }

    public init(paneID: PaneID = PaneID(), conversationID: String? = nil, agent: ConversationAgent = .claude,
                baseFolder: String, folder: String? = nil, title: String? = nil) {
        self.paneID = paneID
        self.conversationID = conversationID
        self.agent = agent
        self.baseFolder = baseFolder
        self.folder = folder ?? baseFolder
        self.title = title
    }

    private enum CodingKeys: String, CodingKey {
        case paneID, conversationID, agent, baseFolder, folder, title
    }

    /// Decode the persisted schema and record recognized keys so channel recovery can reject newer fields.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        decoder.recordKnownKeys(container.allKeys)
        paneID = try container.decode(PaneID.self, forKey: .paneID)
        conversationID = try container.decodeIfPresent(String.self, forKey: .conversationID)
        agent = try container.decodeIfPresent(ConversationAgent.self, forKey: .agent) ?? .claude
        baseFolder = try container.decode(String.self, forKey: .baseFolder)
        folder = try container.decodeIfPresent(String.self, forKey: .folder) ?? baseFolder
        title = try container.decodeIfPresent(String.self, forKey: .title)
    }
}

public extension ConversationState {
    /// The terminal agent state that reads the same, so both are drawn with the same indicators.
    /// A wait for something this version does not know about still counts as a question: it is
    /// better to be asked to look than to miss that the agent is stuck.
    var agentActivity: AgentActivity? {
        if worksInBackground { return .working }
        return switch kind {
        case .working: .working
        case .waiting: waitingFor == .message ? .finished : .awaitingInput
        case .idle, .other: nil
        }
    }
}

public extension ConversationAgent {
    /// nil for an agent MyTerm has no icon for.
    var agentIdentity: AgentIdentity? {
        switch self {
        case .claude: .claude
        case .codex: .codex
        case .grok: .grok
        case .scripted, .other: nil
        }
    }
}

public extension Tab {
    var conversationSession: ConversationPaneSession? {
        guard case .conversation(let session) = content else { return nil }
        return session
    }

    var isConversation: Bool { conversationSession != nil }

    static func conversation(
        id: TabID = TabID(),
        _ session: ConversationPaneSession,
        customTitle: String? = nil
    ) -> Tab {
        Tab(id: id, content: .conversation(session), customTitle: customTitle)
    }
}

/// A workspace as a Companion that does not support conversations may see it. It cannot decode
/// the tab kind, so those tabs are left out and everything pointing at them is repaired.
public struct CompanionWorkspaceView: Equatable, Sendable {
    public let layout: WorkspaceLayout?
    public let groups: [TabGroup]
    public let focusedGroupID: TabGroupID?

    public init(_ workspace: Workspace) {
        let layout = workspace.layout.removingConversations()
        let groups = layout?.orderedGroups ?? []
        self.layout = layout
        self.groups = groups
        focusedGroupID = groups.contains { $0.id == workspace.focusedTabGroupID }
            ? workspace.focusedTabGroupID : groups.first?.id
    }
}

private extension WorkspaceLayout {
    /// nil when nothing under this node can be shown.
    func removingConversations() -> WorkspaceLayout? {
        switch self {
        case .group(let group):
            let tabs = group.tabs.filter { !$0.isConversation }
            guard !tabs.isEmpty else { return nil }
            guard tabs.count != group.tabs.count else { return self }
            // The nearest tab that stays, looking forward first, as closing the hidden one would.
            let selectedIndex = group.tabs.firstIndex { $0.id == group.selectedTabID } ?? 0
            let selected = group.tabs[selectedIndex...].first { !$0.isConversation }
                ?? group.tabs[..<selectedIndex].last { !$0.isConversation }
            return .group(TabGroup(id: group.id, tabs: tabs, selectedTabID: selected?.id))
        case .split(let id, let orientation, let children, let weights):
            let kept = children.enumerated().compactMap { index, child in
                child.removingConversations().map { (node: $0, weight: index < weights.count ? weights[index] : 1) }
            }
            guard let first = kept.first else { return nil }
            guard kept.count > 1 else { return first.node }
            return .split(
                id: id,
                orientation: orientation,
                children: kept.map(\.node),
                weights: WorkspaceLayout.normalizedWeights(kept.map(\.weight), count: kept.count)
            )
        }
    }
}

public extension TabGroup {
    /// Where a position in the list an older Companion sees, without conversations, falls in this
    /// group's own tabs.
    func index(forCompanionIndex companionIndex: Int) -> Int {
        let visible = tabs.indices.filter { !tabs[$0].isConversation }
        guard visible.indices.contains(companionIndex) else {
            // The index came over the link. One outside the list stays outside it, for the
            // store to refuse, without arithmetic that a huge value could overflow.
            if companionIndex == visible.count { return tabs.count }
            return companionIndex < 0 ? companionIndex : max(companionIndex, tabs.count + 1)
        }
        return visible[companionIndex]
    }
}
