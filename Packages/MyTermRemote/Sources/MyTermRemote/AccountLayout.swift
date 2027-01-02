import Foundation

/// The one set of workspaces an account shares between every client. Fields this version does not
/// know are carried in `unknownFields` and written back unchanged.
public struct AccountLayout: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var servers: [Server]
    public var folders: [Folder]
    public var workspaces: [Workspace]
    public var snippets: [Snippet]
    /// Which history of the stored copy this is, not part of what the person sees, so equality
    /// ignores it. It changes when a device finds the relay gone back to an earlier copy, so that
    /// others stop reading what is missing from it as deleted. It cannot change when only devices
    /// older than the restored copy write before a newer one reconnects: to them nothing went
    /// back, and items only the newer device had can then be dropped. The Mac's dated workspace
    /// backups are the recovery for that. A history of writes would not be, since a device away for
    /// a day would fall outside it and bring back tabs that were closed on purpose.
    public var lineage: String?
    public var unknownFields: AccountLayoutUnknownFields

    public static func == (lhs: AccountLayout, rhs: AccountLayout) -> Bool {
        lhs.version == rhs.version && lhs.servers == rhs.servers && lhs.folders == rhs.folders
            && lhs.workspaces == rhs.workspaces && lhs.snippets == rhs.snippets
            && lhs.unknownFields == rhs.unknownFields
    }

    /// A layout from a newer version can be shown but never written back.
    public var isReadOnly: Bool { version != Self.currentVersion }

    /// Profile used for a newly-created Companion browser tab. Existing tabs keep their stored ID.
    /// An unmarked mobile workspace with no published Mac policy remains pending.
    public func browserProfileIDForNewMobileTab(workspaceID: UUID) -> String? {
        guard let workspace = workspaces.first(where: { UUID(uuidString: $0.id) == workspaceID }) else { return nil }
        let policies = workspace.browserPolicies.map { (endpoint: $0.key, policy: $0.value) }
            .sorted { $0.endpoint < $1.endpoint }
        guard !policies.contains(where: { !$0.policy.allowed }) else { return nil }
        if let selected = policies.first {
            let selectedProfile = Self.normalizedProfileID(selected.policy.profileID)
            guard !workspaces.flatMap(\.browserPolicies.values).contains(where: {
                Self.normalizedProfileID($0.profileID) == selectedProfile && !$0.allowed
            }) else {
                return nil
            }
            return selected.policy.profileID
        }
        return policies.isEmpty && workspace.mobileBrowserFallback ? workspace.id : nil
    }

    /// Whether an existing browser tab is allowed to participate in account sign-in sharing.
    /// A denial from any endpoint using the same profile wins across every workspace.
    public func browserSharingAllowed(tabID: UUID, profile: UUID? = nil, serverID: String? = nil) -> Bool {
        guard let workspace = workspaces.first(where: { workspace in
            workspace.groups.contains { $0.tabs.contains { UUID(uuidString: $0.id) == tabID && $0.kind == .browser } }
        }), let tab = workspace.groups.lazy.flatMap(\.tabs).first(where: { UUID(uuidString: $0.id) == tabID }),
              let profileID = tab.profileID ?? (workspace.mobileBrowserFallback ? workspace.id : nil),
              !workspace.browserPolicies.values.contains(where: { !$0.allowed }) else { return false }
        guard profile == nil || Self.normalizedProfileID(profileID) == profile?.uuidString.lowercased(),
              serverID == nil || tab.serverID == serverID,
              !workspace.browserPolicies.isEmpty || workspace.mobileBrowserFallback else { return false }
        return browserSharingAllowed(profileID: profileID)
    }

    public func browserSharingPending(tabID: UUID) -> Bool {
        guard let workspace = workspaces.first(where: { item in
            item.groups.contains { $0.tabs.contains { UUID(uuidString: $0.id) == tabID && $0.kind == .browser } }
        }) else { return false }
        return workspace.browserPolicies.isEmpty && !workspace.mobileBrowserFallback
    }

    /// Logical sharing profile for an existing Companion tab, including an explicitly consented
    /// workspace that still uses its original local WebKit store.
    public func browserProfileIDForMobileTab(tabID: UUID) -> UUID? {
        guard let workspace = workspaces.first(where: { item in
            item.groups.contains { $0.tabs.contains { UUID(uuidString: $0.id) == tabID && $0.kind == .browser } }
        }), let tab = workspace.groups.lazy.flatMap(\.tabs).first(where: { UUID(uuidString: $0.id) == tabID }) else {
            return nil
        }
        return tab.profileID.flatMap(UUID.init(uuidString:))
            ?? (workspace.mobileBrowserFallback ? UUID(uuidString: workspace.id) : nil)
    }

    /// Checks a concrete WebKit profile against every published denial. A workspace allow also
    /// covers existing tabs whose profile predates a settings change.
    public func browserSharingAllowed(profileID: String) -> Bool {
        let normalized = Self.normalizedProfileID(profileID)
        if workspaces.flatMap(\.browserPolicies.values).contains(where: {
            !$0.allowed && Self.normalizedProfileID($0.profileID) == normalized
        }) { return false }
        // Existing tabs retain their profile when the workspace changes its default.
        // A workspace opt-out applies to those older profiles as well.
        for workspace in workspaces where workspace.browserPolicies.values.contains(where: { !$0.allowed }) {
            if workspace.groups.lazy.flatMap(\.tabs).contains(where: {
                $0.kind == .browser && $0.profileID.map(Self.normalizedProfileID) == normalized
            }) { return false }
        }
        return true
    }

    private static func normalizedProfileID(_ value: String) -> String {
        UUID(uuidString: value)?.uuidString.lowercased() ?? value.lowercased()
    }

    public init(version: Int = AccountLayout.currentVersion, servers: [Server] = [], folders: [Folder] = [],
                workspaces: [Workspace] = [], snippets: [Snippet] = [], lineage: String? = nil,
                unknownFields: AccountLayoutUnknownFields = .init()) {
        self.version = version
        self.servers = servers
        self.folders = folders
        self.workspaces = workspaces
        self.snippets = snippets
        self.lineage = lineage
        self.unknownFields = unknownFields
    }

    private enum Keys: String, CodingKey, CaseIterable {
        case version, servers, folders, workspaces, snippets, lineage
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        version = try values.decode(Int.self, forKey: .version)
        servers = try values.decodeIfPresent([Server].self, forKey: .servers) ?? []
        folders = try values.decodeIfPresent([Folder].self, forKey: .folders) ?? []
        workspaces = try values.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
        snippets = try values.decodeIfPresent([Snippet].self, forKey: .snippets) ?? []
        lineage = try values.decodeIfPresent(String.self, forKey: .lineage)
        unknownFields = try .init(decoder, excluding: Keys.self)
    }

    public func encode(to encoder: any Encoder) throws {
        try unknownFields.encode(to: encoder)
        var values = encoder.container(keyedBy: Keys.self)
        try values.encodeIfPresent(lineage, forKey: .lineage)
        try values.encode(version, forKey: .version)
        try values.encode(servers, forKey: .servers)
        try values.encode(folders, forKey: .folders)
        try values.encode(workspaces, forKey: .workspaces)
        try values.encode(snippets, forKey: .snippets)
    }

    public struct Server: Codable, Equatable, Hashable, Sendable, Identifiable {
        /// The server's relay endpoint id.
        public var id: String
        public var name: String
        public var platform: String
        /// Unpadded base64url Ed25519 public key; the pin for the server's TLS.
        public var signingKey: String
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, name: String, platform: String, signingKey: String,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.name = name
            self.platform = platform
            self.signingKey = signingKey
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable { case id, name, platform, signingKey }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            platform = try values.decode(String.self, forKey: .platform)
            signingKey = try values.decode(String.self, forKey: .signingKey)
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(name, forKey: .name)
            try values.encode(platform, forKey: .platform)
            try values.encode(signingKey, forKey: .signingKey)
        }
    }

    public struct Folder: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var color: String?
        public var order: Double
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, title: String, color: String? = nil, order: Double = 0,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.title = title
            self.color = color
            self.order = order
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable { case id, title, color, order }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            color = try values.decodeIfPresent(String.self, forKey: .color)
            order = try values.decodeIfPresent(Double.self, forKey: .order) ?? 0
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(title, forKey: .title)
            try values.encodeIfPresent(color, forKey: .color)
            try values.encode(order, forKey: .order)
        }
    }

    public struct Workspace: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var emoji: String?
        public var color: String?
        public var folderID: String?
        public var isPinned: Bool
        public var order: Double
        /// How the groups are arranged; its leaves name entries in `groups`.
        public var layout: Node
        public var groups: [Group]
        /// Per-Mac browser sharing decisions. Missing entries mean policy is still pending.
        public var browserPolicies: [String: BrowserPolicy]
        /// Set only when Companion explicitly creates a mobile-only workspace consent fallback.
        public var mobileBrowserFallback: Bool
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, title: String, emoji: String? = nil, color: String? = nil, folderID: String? = nil,
                    isPinned: Bool = false, order: Double = 0, layout: Node, groups: [Group],
                    browserPolicies: [String: BrowserPolicy] = [:], mobileBrowserFallback: Bool = false,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.title = title
            self.emoji = emoji
            self.color = color
            self.folderID = folderID
            self.isPinned = isPinned
            self.order = order
            self.layout = layout
            self.groups = groups
            self.browserPolicies = browserPolicies
            self.mobileBrowserFallback = mobileBrowserFallback
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable {
            case id, title, emoji, color, folderID, isPinned, order, layout, groups, browserPolicies, mobileBrowserFallback
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            emoji = try values.decodeIfPresent(String.self, forKey: .emoji)
            color = try values.decodeIfPresent(String.self, forKey: .color)
            folderID = try values.decodeIfPresent(String.self, forKey: .folderID)
            isPinned = try values.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
            order = try values.decodeIfPresent(Double.self, forKey: .order) ?? 0
            layout = try values.decode(Node.self, forKey: .layout)
            groups = try values.decode([Group].self, forKey: .groups)
            browserPolicies = try values.decodeIfPresent([String: BrowserPolicy].self, forKey: .browserPolicies) ?? [:]
            mobileBrowserFallback = try values.decodeIfPresent(Bool.self, forKey: .mobileBrowserFallback) ?? false
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(title, forKey: .title)
            try values.encodeIfPresent(emoji, forKey: .emoji)
            try values.encodeIfPresent(color, forKey: .color)
            try values.encodeIfPresent(folderID, forKey: .folderID)
            try values.encode(isPinned, forKey: .isPinned)
            try values.encode(order, forKey: .order)
            try values.encode(layout, forKey: .layout)
            try values.encode(groups, forKey: .groups)
            if !browserPolicies.isEmpty { try values.encode(browserPolicies, forKey: .browserPolicies) }
            if mobileBrowserFallback { try values.encode(true, forKey: .mobileBrowserFallback) }
        }
    }

    /// An explicit browser policy published by one Mac endpoint. Profile IDs are logical,
    /// account-stable UUID strings and are selected when new mobile tabs are created.
    public struct BrowserPolicy: Codable, Equatable, Hashable, Sendable {
        public var allowed: Bool
        public var profileID: String

        public init(allowed: Bool, profileID: String) {
            self.allowed = allowed
            self.profileID = profileID
        }
    }

    public enum Axis: String, Codable, Sendable { case horizontal, vertical }

    /// `{"group":id}` or `{"split":id,"axis":…,"weights":[…],"children":[…]}`.
    public indirect enum Node: Codable, Equatable, Sendable {
        case group(String)
        case split(id: String, axis: Axis, weights: [Double], children: [Node])

        private enum Keys: String, CodingKey { case group, split, axis, weights, children }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            if let group = try values.decodeIfPresent(String.self, forKey: .group) {
                self = .group(group)
                return
            }
            self = .split(id: try values.decode(String.self, forKey: .split),
                          axis: try values.decode(Axis.self, forKey: .axis),
                          weights: try values.decode([Double].self, forKey: .weights),
                          children: try values.decode([Node].self, forKey: .children))
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: Keys.self)
            switch self {
            case .group(let id):
                try values.encode(id, forKey: .group)
            case .split(let id, let axis, let weights, let children):
                try values.encode(id, forKey: .split)
                try values.encode(axis, forKey: .axis)
                try values.encode(weights, forKey: .weights)
                try values.encode(children, forKey: .children)
            }
        }

        public var groupIDs: [String] {
            switch self {
            case .group(let id): [id]
            case .split(_, _, _, let children): children.flatMap(\.groupIDs)
            }
        }
    }

    public struct Group: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var tabs: [Tab]
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, tabs: [Tab], unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.tabs = tabs
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable { case id, tabs }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            tabs = try values.decode([Tab].self, forKey: .tabs)
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(tabs, forKey: .tabs)
        }
    }

    /// Open-ended, so a tab kind added later survives being read and written by this version.
    public struct TabKind: RawRepresentable, Codable, Hashable, Sendable {
        public var rawValue: String
        public init(rawValue: String) { self.rawValue = rawValue }
        public static let terminal = TabKind(rawValue: "terminal")
        public static let browser = TabKind(rawValue: "browser")
        public static let conversation = TabKind(rawValue: "conversation")
    }

    public struct Conversation: Codable, Equatable, Hashable, Sendable {
        public var id: String
        public var agent: String
        public var baseFolder: String
        public var folder: String
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, agent: String, baseFolder: String, folder: String,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.agent = agent
            self.baseFolder = baseFolder
            self.folder = folder
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable { case id, agent, baseFolder, folder }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            agent = try values.decode(String.self, forKey: .agent)
            baseFolder = try values.decode(String.self, forKey: .baseFolder)
            folder = try values.decode(String.self, forKey: .folder)
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(agent, forKey: .agent)
            try values.encode(baseFolder, forKey: .baseFolder)
            try values.encode(folder, forKey: .folder)
        }
    }

    public struct Tab: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var customTitle: String?
        public var kind: TabKind
        public var serverID: String
        public var sessionID: String?
        public var directory: String?
        public var url: String?
        public var profileID: String?
        public var conversation: Conversation?
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, title: String, customTitle: String? = nil, kind: TabKind, serverID: String,
                    sessionID: String? = nil, directory: String? = nil, url: String? = nil,
                    profileID: String? = nil, conversation: Conversation? = nil,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.title = title
            self.customTitle = customTitle
            self.kind = kind
            self.serverID = serverID
            self.sessionID = sessionID
            self.directory = directory
            self.url = url
            self.profileID = profileID
            self.conversation = conversation
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable {
            case id, title, customTitle, kind, serverID, sessionID, directory, url, profileID, conversation
        }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            customTitle = try values.decodeIfPresent(String.self, forKey: .customTitle)
            kind = try values.decode(TabKind.self, forKey: .kind)
            serverID = try values.decode(String.self, forKey: .serverID)
            sessionID = try values.decodeIfPresent(String.self, forKey: .sessionID)
            directory = try values.decodeIfPresent(String.self, forKey: .directory)
            url = try values.decodeIfPresent(String.self, forKey: .url)
            profileID = try values.decodeIfPresent(String.self, forKey: .profileID)
            conversation = try values.decodeIfPresent(Conversation.self, forKey: .conversation)
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(title, forKey: .title)
            try values.encodeIfPresent(customTitle, forKey: .customTitle)
            try values.encode(kind, forKey: .kind)
            try values.encode(serverID, forKey: .serverID)
            try values.encodeIfPresent(sessionID, forKey: .sessionID)
            try values.encodeIfPresent(directory, forKey: .directory)
            try values.encodeIfPresent(url, forKey: .url)
            try values.encodeIfPresent(profileID, forKey: .profileID)
            try values.encodeIfPresent(conversation, forKey: .conversation)
        }
    }

    public struct Snippet: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var text: String
        /// "prompt" or "command".
        public var kind: String
        public var workspaceID: String?
        public var unknownFields: AccountLayoutUnknownFields

        public init(id: String, title: String, text: String, kind: String = "prompt", workspaceID: String? = nil,
                    unknownFields: AccountLayoutUnknownFields = .init()) {
            self.id = id
            self.title = title
            self.text = text
            self.kind = kind
            self.workspaceID = workspaceID
            self.unknownFields = unknownFields
        }

        private enum Keys: String, CodingKey, CaseIterable { case id, title, text, kind, workspaceID }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Keys.self)
            id = try values.decode(String.self, forKey: .id)
            title = try values.decode(String.self, forKey: .title)
            text = try values.decode(String.self, forKey: .text)
            kind = try values.decode(String.self, forKey: .kind)
            workspaceID = try values.decodeIfPresent(String.self, forKey: .workspaceID)
            unknownFields = try .init(decoder, excluding: Keys.self)
        }

        public func encode(to encoder: any Encoder) throws {
            try unknownFields.encode(to: encoder)
            var values = encoder.container(keyedBy: Keys.self)
            try values.encode(id, forKey: .id)
            try values.encode(title, forKey: .title)
            try values.encode(text, forKey: .text)
            try values.encode(kind, forKey: .kind)
            try values.encodeIfPresent(workspaceID, forKey: .workspaceID)
        }
    }
}
