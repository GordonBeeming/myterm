import Foundation

public struct RemoteWorkspaceProjection: Codable, Equatable, Sendable {
    public let folders: [RemoteFolderProjection]
    public let workspaces: [RemoteWorkspaceItem]
    /// nil identifies an older host without a shared snippet catalog.
    public let terminalSnippets: [TerminalSnippet]?
    /// Whether a new conversation can be started. nil identifies an older host that cannot carry
    /// conversations over the link; false still allows reopening existing ones.
    public let offersConversations: Bool?
    /// True when conversation tabs were left out because the full description would not fit in one
    /// message, so the Companion can say why they are missing.
    public let conversationsOmitted: Bool?

    public init(folders: [RemoteFolderProjection], workspaces: [RemoteWorkspaceItem],
                terminalSnippets: [TerminalSnippet]? = nil, offersConversations: Bool? = nil,
                conversationsOmitted: Bool? = nil) {
        self.folders = folders
        self.workspaces = workspaces
        self.terminalSnippets = terminalSnippets
        self.offersConversations = offersConversations
        self.conversationsOmitted = conversationsOmitted
    }
}

public struct RemoteFolderProjection: Codable, Equatable, Sendable {
    public let id: WorkspaceFolderID
    public let title: String
    public let color: WorkspaceFolderColor

    public init(id: WorkspaceFolderID, title: String, color: WorkspaceFolderColor) {
        self.id = id
        self.title = title
        self.color = color
    }
}

public struct RemoteWorkspaceItem: Codable, Equatable, Sendable {
    public let id: WorkspaceID
    public let title: String
    public let folderID: WorkspaceFolderID?
    public let isPinned: Bool
    public let color: WorkspaceColor?
    public let emoji: String?
    public let preferences: TerminalPreferences?
    public let layout: RemotePaneLayout?
    public let focusedGroupID: TabGroupID?
    public let groups: [RemoteTabGroupProjection]

    public init(id: WorkspaceID, title: String, folderID: WorkspaceFolderID?, isPinned: Bool,
                color: WorkspaceColor?, emoji: String?, preferences: TerminalPreferences? = nil,
                layout: RemotePaneLayout? = nil, focusedGroupID: TabGroupID? = nil,
                groups: [RemoteTabGroupProjection]) {
        self.id = id
        self.title = title
        self.folderID = folderID
        self.isPinned = isPinned
        self.color = color
        self.emoji = emoji
        self.preferences = preferences
        self.layout = layout
        self.focusedGroupID = focusedGroupID
        self.groups = groups
    }
}

public struct RemoteTabGroupProjection: Codable, Equatable, Sendable {
    public let id: TabGroupID
    public let selectedTabID: TabID?
    public let tabs: [RemoteTabProjection]

    public init(id: TabGroupID, selectedTabID: TabID? = nil,
                tabs: [RemoteTabProjection]) {
        self.id = id
        self.selectedTabID = selectedTabID
        self.tabs = tabs
    }
}

public indirect enum RemotePaneLayout: Codable, Equatable, Hashable, Sendable {
    case group(TabGroupID)
    case split(id: SplitNodeID, orientation: SplitOrientation,
               children: [RemotePaneLayout], weights: [Double])

    private enum CodingKeys: String, CodingKey {
        case type, groupID, id, orientation, children, weights
    }

    private enum NodeType: String, Codable {
        case group, split
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(NodeType.self, forKey: .type) {
        case .group:
            self = .group(try container.decode(TabGroupID.self, forKey: .groupID))
        case .split:
            let children = try container.decode([RemotePaneLayout].self, forKey: .children)
            self = .split(
                id: try container.decode(SplitNodeID.self, forKey: .id),
                orientation: try container.decode(SplitOrientation.self, forKey: .orientation),
                children: children,
                weights: WorkspaceLayout.normalizedWeights(
                    (try? container.decode([Double].self, forKey: .weights)) ?? [],
                    count: children.count
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .group(let groupID):
            try container.encode(NodeType.group, forKey: .type)
            try container.encode(groupID, forKey: .groupID)
        case .split(let id, let orientation, let children, let weights):
            try container.encode(NodeType.split, forKey: .type)
            try container.encode(id, forKey: .id)
            try container.encode(orientation, forKey: .orientation)
            try container.encode(children, forKey: .children)
            try container.encode(
                WorkspaceLayout.normalizedWeights(weights, count: children.count),
                forKey: .weights
            )
        }
    }

    public var orderedGroupIDs: [TabGroupID] {
        switch self {
        case .group(let id): [id]
        case .split(_, _, let children, _): children.flatMap(\.orderedGroupIDs)
        }
    }
}

public enum RemoteTabKind: String, Codable, Equatable, Sendable {
    case terminal
    case browser
    /// An older peer cannot decode this, so it is only sent where conversations are supported.
    case conversation
}

/// What a conversation tab shows. The transcript itself travels over the conversation tunnel.
public struct RemoteConversationProjection: Codable, Equatable, Sendable {
    /// nil until the first message creates the conversation.
    public let conversationID: String?
    public let agent: ConversationAgent
    public let baseFolder: String
    public let folder: String

    public init(conversationID: String? = nil, agent: ConversationAgent, baseFolder: String,
                folder: String) {
        self.conversationID = conversationID
        self.agent = agent
        self.baseFolder = baseFolder
        self.folder = folder
    }
}

public struct RemoteTabProjection: Codable, Equatable, Sendable {
    public let id: TabID
    public let title: String
    public let kind: RemoteTabKind
    public let terminalSessionID: TerminalSessionID?
    public let browserURL: URL?
    public let workingDirectory: URL?
    public let isRunning: Bool?
    public let agentActivity: AgentActivity?
    /// Host event time, absent when connected to an older host.
    public let agentActivityDate: Date?
    /// The line the agent last reported about its work. Absent from older hosts, and when the
    /// agent reports no status.
    public let agentStatusLine: String?
    /// When the agent last changed state, of any kind, which `agentActivityDate` does not track
    /// for working. Absent from older hosts.
    public let agentLastChangeDate: Date?
    /// Identifies the website data store backing this browser tab on the host, so a companion can
    /// key its own store the same way and inherit the workspace's browser-data boundary instead of
    /// inventing one. Absent from hosts that predate companion cookie sharing.
    public let browserProfileStoreID: UUID?
    /// Present on conversation tabs only, and absent from older hosts.
    public let conversation: RemoteConversationProjection?

    public var isConversation: Bool { kind == .conversation }

    public init(id: TabID, title: String, kind: RemoteTabKind,
                terminalSessionID: TerminalSessionID?, browserURL: URL? = nil,
                workingDirectory: URL? = nil, isRunning: Bool? = nil,
                agentActivity: AgentActivity? = nil, agentActivityDate: Date? = nil,
                agentStatusLine: String? = nil, agentLastChangeDate: Date? = nil,
                browserProfileStoreID: UUID? = nil, conversation: RemoteConversationProjection? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.terminalSessionID = terminalSessionID
        self.browserURL = browserURL
        self.workingDirectory = workingDirectory
        self.isRunning = isRunning
        self.agentActivity = agentActivity
        self.agentActivityDate = agentActivityDate
        self.agentStatusLine = agentStatusLine
        self.agentLastChangeDate = agentLastChangeDate
        self.browserProfileStoreID = browserProfileStoreID
        self.conversation = conversation
    }
}

public struct RemoteEmptyPayload: Codable, Equatable, Sendable {
    public init() {}
}

public struct RemoteClosePayload: Codable, Equatable, Sendable {
    public let confirmedActiveProcesses: Bool
    public let confirmationToken: String?

    public init(confirmedActiveProcesses: Bool = false, confirmationToken: String? = nil) {
        self.confirmedActiveProcesses = confirmedActiveProcesses
        self.confirmationToken = confirmationToken
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        confirmedActiveProcesses = try container.decodeIfPresent(
            Bool.self,
            forKey: .confirmedActiveProcesses
        ) ?? false
        confirmationToken = try container.decodeIfPresent(String.self, forKey: .confirmationToken)
    }
}

public struct RemoteCloseConfirmation: Codable, Equatable, Sendable {
    public let processNames: [String]
    public let confirmationToken: String

    public init(processNames: [String], confirmationToken: String) {
        self.processNames = processNames
        self.confirmationToken = confirmationToken
    }
}

public struct RemoteIdentifierResult: Codable, Equatable, Sendable {
    public let id: UUID
    public init(id: UUID) { self.id = id }
}

public struct RemoteWorkspaceCreatePayload: Codable, Equatable, Sendable {
    public let title: String?
    public let folderID: WorkspaceFolderID?
    public init(title: String? = nil, folderID: WorkspaceFolderID? = nil) {
        self.title = title
        self.folderID = folderID
    }
}

public struct RemoteRenamePayload: Codable, Equatable, Sendable {
    public let title: String?
    public init(title: String?) { self.title = title }
}

public struct RemoteReorderPayload: Codable, Equatable, Sendable {
    public let beforeID: UUID?
    public init(beforeID: UUID?) { self.beforeID = beforeID }
}

public struct RemoteWorkspaceMovePayload: Codable, Equatable, Sendable {
    public let destinationFolderID: WorkspaceFolderID?
    public let beforeWorkspaceID: WorkspaceID?

    public init(
        destinationFolderID: WorkspaceFolderID?,
        beforeWorkspaceID: WorkspaceID? = nil
    ) {
        self.destinationFolderID = destinationFolderID
        self.beforeWorkspaceID = beforeWorkspaceID
    }
}

public struct RemoteBooleanPayload: Codable, Equatable, Sendable {
    public let value: Bool
    public init(value: Bool) { self.value = value }
}

public struct RemoteColorPayload: Codable, Equatable, Sendable {
    public let value: String?
    public init(value: String?) { self.value = value }
}

public struct RemoteFolderCreatePayload: Codable, Equatable, Sendable {
    public let title: String?
    public let color: WorkspaceFolderColor
    public init(title: String? = nil, color: WorkspaceFolderColor = .blue) {
        self.title = title
        self.color = color
    }
}

public struct RemoteTabCreatePayload: Codable, Equatable, Sendable {
    public let kind: RemoteTabKind
    public let url: URL?
    public init(kind: RemoteTabKind, url: URL? = nil) {
        self.kind = kind
        self.url = url
    }
}

public struct RemoteTabIndexPayload: Codable, Equatable, Sendable {
    public let index: Int
    public init(index: Int) { self.index = index }
}

public struct RemoteTabMovePayload: Codable, Equatable, Sendable {
    public let destinationGroupID: TabGroupID
    public let index: Int?
    public init(destinationGroupID: TabGroupID, index: Int? = nil) {
        self.destinationGroupID = destinationGroupID
        self.index = index
    }
}

public struct RemoteTabSplitPayload: Codable, Equatable, Sendable {
    public let targetGroupID: TabGroupID
    public let edge: PaneEdge
    public init(targetGroupID: TabGroupID, edge: PaneEdge) {
        self.targetGroupID = targetGroupID
        self.edge = edge
    }
}

public enum RemoteTerminalImageType: String, Codable, Equatable, Sendable {
    case png = "image/png"
    case jpeg = "image/jpeg"
}

public struct RemoteTerminalImagePayload: Codable, Equatable, Sendable {
    public static let maximumBytes = 8 * 1_024 * 1_024
    public let leaseID: UUID
    public let generation: UUID
    public let contentType: RemoteTerminalImageType
    public let bytes: Data

    public init(leaseID: UUID, generation: UUID, contentType: RemoteTerminalImageType,
                bytes: Data) throws {
        guard !bytes.isEmpty, bytes.count <= Self.maximumBytes else {
            throw CocoaError(.coderInvalidValue)
        }
        self.leaseID = leaseID
        self.generation = generation
        self.contentType = contentType
        self.bytes = bytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            leaseID: container.decode(UUID.self, forKey: .leaseID),
            generation: container.decode(UUID.self, forKey: .generation),
            contentType: container.decode(RemoteTerminalImageType.self, forKey: .contentType),
            bytes: container.decode(Data.self, forKey: .bytes)
        )
    }
}

public struct RemoteImageAbortPayload: Codable, Equatable, Sendable {
    public static let capability = "terminal-image-abort-v1"
    public let transferID: UUID

    public init(transferID: UUID) { self.transferID = transferID }
}

public struct RemoteImageChunkPayload: Codable, Equatable, Sendable {
    public static let maximumChunkBytes = 64 * 1_024
    public static let maximumTotalBytes = 8 * 1_024 * 1_024
    public static let maximumChunkCount = 256

    public let transferID: UUID
    public let leaseID: UUID
    public let generation: UUID
    public let contentType: RemoteTerminalImageType
    public let chunkIndex: Int
    public let chunkCount: Int
    public let totalBytes: Int
    public let bytes: Data

    public init(transferID: UUID, leaseID: UUID, generation: UUID,
                contentType: RemoteTerminalImageType, chunkIndex: Int, chunkCount: Int,
                totalBytes: Int, bytes: Data) throws {
        guard chunkCount > 0, chunkCount <= Self.maximumChunkCount,
              chunkIndex >= 0, chunkIndex < chunkCount,
              totalBytes > 0, totalBytes <= Self.maximumTotalBytes,
              !bytes.isEmpty, bytes.count <= Self.maximumChunkBytes,
              bytes.count <= totalBytes else {
            throw CocoaError(.coderInvalidValue)
        }
        self.transferID = transferID
        self.leaseID = leaseID
        self.generation = generation
        self.contentType = contentType
        self.chunkIndex = chunkIndex
        self.chunkCount = chunkCount
        self.totalBytes = totalBytes
        self.bytes = bytes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            transferID: container.decode(UUID.self, forKey: .transferID),
            leaseID: container.decode(UUID.self, forKey: .leaseID),
            generation: container.decode(UUID.self, forKey: .generation),
            contentType: container.decode(RemoteTerminalImageType.self, forKey: .contentType),
            chunkIndex: container.decode(Int.self, forKey: .chunkIndex),
            chunkCount: container.decode(Int.self, forKey: .chunkCount),
            totalBytes: container.decode(Int.self, forKey: .totalBytes),
            bytes: container.decode(Data.self, forKey: .bytes)
        )
    }
}

/// Binds a tab to a conversation the Companion created or picked.
public struct RemoteConversationAttachPayload: Codable, Equatable, Sendable {
    public static let maximumConversationIDBytes = 256

    public let conversationID: String
    /// The conversation this one takes over from, when a refused first message led to a second.
    public let replacing: String?

    public init(conversationID: String, replacing: String? = nil) {
        self.conversationID = conversationID
        self.replacing = replacing
    }

    private enum CodingKeys: String, CodingKey {
        case conversationID, replacing
    }

    /// Peer-supplied IDs are bounded here so no handler sees an unchecked one.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func boundedID(_ id: String, forKey key: CodingKeys) throws -> String {
            guard !id.isEmpty, id.utf8.count <= Self.maximumConversationIDBytes else {
                throw DecodingError.dataCorruptedError(
                    forKey: key, in: container, debugDescription: "Conversation ID is empty or too long.")
            }
            return id
        }
        conversationID = try boundedID(
            container.decode(String.self, forKey: .conversationID), forKey: .conversationID)
        replacing = try container.decodeIfPresent(String.self, forKey: .replacing)
            .map { try boundedID($0, forKey: .replacing) }
    }
}

/// Where the Mac put the conversation, which may not be the tab that asked.
public struct RemoteConversationAttachResult: Codable, Equatable, Sendable {
    public let workspaceID: WorkspaceID
    public let groupID: TabGroupID
    public let tabID: TabID

    public init(workspaceID: WorkspaceID, groupID: TabGroupID, tabID: TabID) {
        self.workspaceID = workspaceID
        self.groupID = groupID
        self.tabID = tabID
    }
}

public enum RemoteSettingsScope: Codable, Equatable, Sendable {
    case global
    case folder(WorkspaceFolderID)
    case workspace(WorkspaceID)
}

public enum RemoteSettingField: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case browserDataScope
    case webLinkDestination
    case webLinkRules
    case textFileOpenCommand
    case nativeTextFilePatterns
    case browserFilePatterns
    case allowsLocalFileJavaScript
    case sharesBrowserSignInsWithCompanion
    // Decode reset lists sent by older companions after a Mac update.
    case companionBrowserMode
    /// Retired: the sidebar has one density now. Kept so a Companion built before that can still
    /// send a settings update that names it; the Mac ignores it.
    case compactSidebar
    case fontPostScriptName
    case fontSize
    case terminalAppearance
    case terminalTheme
    case shell
    case newSessionWorkingDirectory
    case scrollbackLines
    case cursorShape
    case cursorBlink
    case optionAsMeta
    case lineEditingMode
}

public struct RemoteSettingsUpdatePayload: Codable, Equatable, Sendable {
    public let scope: RemoteSettingsScope
    public let patch: TerminalPreferencesOverrides
    public let reset: [RemoteSettingField]

    public init(
        scope: RemoteSettingsScope,
        patch: TerminalPreferencesOverrides,
        reset: [RemoteSettingField] = []
    ) {
        self.scope = scope
        self.patch = patch
        self.reset = reset
    }

    public init(
        scope: RemoteSettingsScope,
        overrides: TerminalPreferencesOverrides,
        reset: [RemoteSettingField] = []
    ) {
        self.init(scope: scope, patch: overrides, reset: reset)
    }
}

/// A companion's diagnostics log, on its way to the Mac it is paired with.
///
/// The text is compressed because a log is highly repetitive, and bounded because a phone must not
/// be able to fill the Mac's disk. The companion sends the newest entries that fit rather than
/// splitting a log across messages: the log is already capped, so one message is enough.
public struct RemoteDiagnosticsPayload: Codable, Equatable, Sendable {
    /// Base64 in JSON expands this by about a third, and the encoded command has its own
    /// 192 KiB bound, so the compressed text has to stay well inside it.
    public static let maximumCompressedBytes = 128 * 1_024
    public static let maximumDeviceNameCharacters = 64

    /// A label for the folder the Mac files this under. Treated as untrusted text, never as a path.
    public let deviceName: String
    public let capturedAt: Date
    /// zlib-compressed UTF-8 log text.
    public let compressed: Data

    /// The largest log this may expand to. A small stream can inflate to hundreds of megabytes,
    /// so the decompressed size is bounded too, not only the bytes on the wire.
    public static let maximumExpandedBytes = 4 * 1_024 * 1_024

    public init(deviceName: String, capturedAt: Date, compressed: Data) throws {
        guard !compressed.isEmpty, compressed.count <= Self.maximumCompressedBytes else {
            throw RemoteProtocolError.invalidDiagnostics
        }
        self.deviceName = String(deviceName.prefix(Self.maximumDeviceNameCharacters))
        self.capturedAt = capturedAt
        self.compressed = compressed
    }

    private enum CodingKeys: String, CodingKey {
        case deviceName, capturedAt, compressed
    }

    /// Decoding goes through the same checks. The synthesised version assigned the properties
    /// directly, so peer-supplied JSON reached the host without being validated at all.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            deviceName: try container.decode(String.self, forKey: .deviceName),
            capturedAt: try container.decode(Date.self, forKey: .capturedAt),
            compressed: try container.decode(Data.self, forKey: .compressed)
        )
    }
}

public enum RemoteProtocolError: Error, Equatable, Sendable {
    case invalidDiagnostics
}
